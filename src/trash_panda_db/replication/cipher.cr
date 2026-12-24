require "openssl"
require "base64"
require "random/secure"

lib LibCrypto
  EVP_CTRL_AEAD_SET_IVLEN = 0x9
  EVP_CTRL_AEAD_GET_TAG   = 0x10
  EVP_CTRL_AEAD_SET_TAG   = 0x11

  fun evp_cipher_ctx_new = EVP_CIPHER_CTX_new : EVP_CIPHER_CTX
  fun evp_cipher_ctx_free = EVP_CIPHER_CTX_free(ctx : EVP_CIPHER_CTX) : Void
  fun evp_get_cipherbyname = EVP_get_cipherbyname(name : UInt8*) : EVP_CIPHER
  fun evp_cipherinit_ex = EVP_CipherInit_ex(ctx : EVP_CIPHER_CTX, type : EVP_CIPHER, impl : Void*, key : UInt8*, iv : UInt8*, enc : Int32) : Int32
  fun evp_cipher_ctx_ctrl = EVP_CIPHER_CTX_ctrl(ctx : EVP_CIPHER_CTX, type : Int32, arg : Int32, ptr : Void*) : Int32
  fun evp_cipherupdate = EVP_CipherUpdate(ctx : EVP_CIPHER_CTX, out : UInt8*, outl : Int32*, in : UInt8*, inl : Int32) : Int32
  fun evp_cipherfinal_ex = EVP_CipherFinal_ex(ctx : EVP_CIPHER_CTX, out : UInt8*, outl : Int32*) : Int32
  fun evp_cipher_ctx_set_padding = EVP_CIPHER_CTX_set_padding(ctx : EVP_CIPHER_CTX, x : Int32) : Int32
end

module TrashPandaDB::Replication
  # ChaCha20-Poly1305 AEAD cipher for Raft RPC transport (issue #97).
  #
  # Version 3 wire layout (current):
  #   VERSION(1)=0x03 || SALT(8) || SEQ(4, big-endian) || ciphertext || tag(16)
  #
  # Nonce (96-bit) = SALT || SEQ, where SEQ comes from one shared send
  # counter across requests and replies. Direction is authenticated in AAD;
  # sharing the sequence namespace guarantees a request and a reply from the
  # same Cipher instance can never reuse a nonce.
  #
  # The salt is 64 bits of fresh randomness per Cipher instance. Two
  # instances created under the same key (e.g. a node and its restart)
  # reuse a full (salt, seq) nonce only on a 64-bit salt collision -- and,
  # unlike the version-2 layout's 32-bit salt (collision probability
  # ~2^-32 per restart pair, see C-05 residual), that space is wide enough
  # that collisions are not a practical concern. The tradeoff is the
  # 32-bit sequence field: one instance may send at most 2^32-1 messages
  # under one salt, and `next_send_seq` raises OverflowError at that bound
  # (restarting the instance installs a fresh salt) instead of wrapping
  # into nonce reuse. At Raft RPC rates (tens of heartbeats/sec per peer)
  # that bound is unreachable in practice.
  #
  # AAD = VERSION || direction || SALT || SEQ, fed to EVP before the
  # ciphertext. The version and direction bytes separate frame versions
  # and RPC requests from replies, so a captured request cannot be
  # reflected back to its sender as a reply (or vice versa): the tag will
  # not verify under the other direction's AAD. Each call site states the
  # direction it expects.
  #
  # Replay protection: an IPsec-style sliding window of 128 sequence
  # numbers is kept per (SALT, direction). Keying by the sender's salt
  # is what makes this work cluster-wide: every node has its own salt,
  # so interleaved RPCs from different peers (fresh TCP connection per
  # RPC, freely reordered across connections) land in different windows
  # and never false-reject each other, while a replay of one peer's frame
  # hits that peer's window. RESIDUAL (R-09 / issue #219): the windows
  # are memory-only, so after a receiver restart a captured v3 frame
  # from a *previous sender incarnation's* salt can be replayed once
  # (the restarted receiver has no window for that salt yet; a restarted
  # sender's fresh salt cannot reproduce it, and the sender's own restart
  # never reuses a (salt, seq) nonce -- the collision space is 64-bit).
  # Persisting per-sender high-water marks to disk is deliberately NOT
  # done: the cost (per-frame durable writes, salt bookkeeping across
  # restarts) outweighs one replay of a single authenticated Raft RPC
  # whose effect is further bounded by the log/term/commit guards in
  # raft_node. Documented residual, accepted for #219. The same applies
  # to opted-in v2 windows (4-byte salt). Plaintext mode (no key) has no
  # replay protection at all -- that is R-02 / issue #208 territory, not
  # fixed here. Out-of-order delivery within the window is
  # accepted; exact replays and seqs older than the window are rejected.
  # The window is advanced only after the AEAD tag verifies, so forged
  # packets cannot poison it. The number of windows is bounded
  # (MAX_WINDOWS): inserting a window beyond the bound evicts the
  # least-recently-active one, so a flood of distinct valid salts (only
  # possible for a key holder) cannot grow receiver memory without limit.
  # Eviction only weakens replay protection for the evicted sender until
  # its next accepted frame recreates the window.
  #
  # Mixed-version tolerance (opt-in only, R-09 / issue #219): v3 frames
  # are emitted and always accepted. A frame starting with VERSION_V2
  # (previous format: VERSION(1) || SALT(4) || SEQ(8 BE) || ct || tag; same
  # nonce/AAD construction with a 32-bit salt -- see above for its
  # restart-collision limitation) and a frame starting with neither
  # (the legacy pre-#97 format: nonce[12] || ct || tag[16], random nonce,
  # no AAD, no replay protection, no direction binding -- a captured
  # frame can be replayed forever) are accepted ONLY when the receiver
  # explicitly opted in: TPDB_ALLOW_LEGACY_FRAMES=1 in the environment, or
  # the constructor's allow_legacy_frames flag. The default is OFF, so a
  # rolling upgrade no longer silently keeps the forever-replay class
  # open. Removal timeline: the v2/legacy decrypt paths are scheduled
  # for removal once every supported peer emits v3; set the opt-in only
  # for the duration of such an upgrade and unset it as soon as all peers
  # have upgraded (see README "Transport Encryption"). A legacy frame
  # whose random nonce starts with 0x02 or 0x03 is misparsed as v2/v3 and
  # dropped even with the opt-in (probability 1/128 combined per message;
  # Raft retries the RPC). A v3 frame sent to an old peer fails its tag
  # check and is dropped the same way, so mixed clusters degrade to
  # retries until peers upgrade.
  #
  # Every OpenSSL call's return value is checked: a failed init/update/
  # final must never silently produce a frame with a truncated tag or
  # uninitialized ciphertext. Encryption raises on failure (the caller
  # retries the RPC); decryption returns nil (frame dropped) on failure.
  #
  # This is a class (not a struct) because the send counter and receive
  # windows are shared mutable state: RaftNode holds one Cipher and calls
  # it from many fibers. All mutable state is serialized by one mutex.
  class Cipher
    TAG_SIZE          = 16
    NONCE_SIZE        = 12
    KEY_SIZE          = 32
    # Version-3 salt: 64 bits of per-instance randomness (C-05 residual).
    SALT_SIZE         = 8
    # Version-3 sequence size; the nonce is exactly SALT(8) || SEQ(4).
    SEQ_SIZE          = 4
    # Version-2 layout, retained only so v2 frames still decrypt during a
    # rolling upgrade when the operator opted in (see class docs):
    # 32-bit salt, 64-bit sequence, nonce = SALT || SEQ.
    # Environment variable that opts this receiver into decrypting
    # pre-v3 (v2 and legacy) frames, for rolling upgrades only.
    ALLOW_LEGACY_FRAMES_ENV = "TPDB_ALLOW_LEGACY_FRAMES"
    SALT_SIZE_V2      = 4
    SEQ_SIZE_V2       = 8
    HEADER_SIZE       = 1 + SALT_SIZE + SEQ_SIZE
    HEADER_SIZE_V2    = 1 + SALT_SIZE_V2 + SEQ_SIZE_V2
    VERSION_V3        = 0x03_u8
    VERSION_V2        = 0x02_u8
    WINDOW_SIZE       = 128
    # Bound on simultaneously tracked replay windows (one per sender salt
    # per direction); see the class docs for the eviction policy.
    MAX_WINDOWS       = 1024
    DIRECTION_REQUEST = 0x01_u8
    DIRECTION_REPLY   = 0x02_u8

    # Raised when an OpenSSL call reports failure. Encryption surfaces it
    # to the caller (RPC is retried); decryption converts it to a dropped
    # frame.
    class CryptoError < Exception
    end

    # One sender's replay window for one direction. Bit (WINDOW_SIZE-1)
    # is the highest seq seen; bit (WINDOW_SIZE-1-diff) is seq
    # (highest - diff). Guarded by the owning Cipher's mutex.
    private class Window
      property highest : UInt64 = 0_u64
      property bits : UInt128 = 0_u128
      # Monotonic activity stamp (Cipher's own counter, only ever compared
      # between windows of the same Cipher) used for LRU eviction.
      property touched : UInt64 = 0_u64

      def fresh?(seq : UInt64) : Bool
        return false if seq == 0
        return true if seq > @highest
        diff = @highest - seq
        return false if diff >= WINDOW_SIZE
        ((@bits >> (WINDOW_SIZE - 1 - diff.to_i)) & 1_u128) == 0
      end

      # Records seq. Caller must have checked fresh? under the same lock;
      # decrypt rechecks inside mark so concurrent duplicates cannot race.
      def mark(seq : UInt64) : Bool
        return false unless fresh?(seq)
        if seq > @highest
          shift = seq - @highest
          if shift >= WINDOW_SIZE
            @bits = 0_u128
          else
            # Advancing the highest seq grows every seen seq's diff, so
            # its bit index (WINDOW_SIZE-1-diff) moves right by shift.
            @bits >>= shift.to_i
          end
          @highest = seq
          @bits |= (1_u128 << (WINDOW_SIZE - 1))
        else
          @bits |= (1_u128 << (WINDOW_SIZE - 1 - (@highest - seq).to_i))
        end
        true
      end
    end

    getter salt : Bytes
    getter allow_legacy_frames : Bool

    def self.from_hex(hex : String, allow_legacy_frames : Bool? = nil) : Cipher
      raise ArgumentError.new("TPDB_REPLICATION_KEY must be 64 hex chars (32 bytes), got #{hex.size} chars") unless hex.size == 64
      new(hex.hexbytes, allow_legacy_frames: allow_legacy_frames)
    end

    # True iff the operator explicitly opted this process into accepting
    # pre-v3 frames (TPDB_ALLOW_LEGACY_FRAMES=1 exactly). Anything else
    # (unset, empty, "0", "true") leaves the gate closed.
    def self.allow_legacy_frames_from_env : Bool
      ENV[ALLOW_LEGACY_FRAMES_ENV]? == "1"
    end

    # allow_legacy_frames gates decrypting v2/legacy frames (see class
    # docs). nil (the default) reads TPDB_ALLOW_LEGACY_FRAMES from the
    # environment; false rejects pre-v3 frames outright; true accepts
    # them (v2 with replay windows, legacy with none -- hence the opt-in).
    def initialize(@key : Bytes, @salt : Bytes = Random::Secure.random_bytes(SALT_SIZE), allow_legacy_frames : Bool? = nil)
      raise ArgumentError.new("cipher key must be #{KEY_SIZE} bytes, got #{@key.size}") unless @key.size == KEY_SIZE
      raise ArgumentError.new("cipher salt must be #{SALT_SIZE} bytes, got #{@salt.size}") unless @salt.size == SALT_SIZE
      @salt = @salt.dup
      @allow_legacy_frames = allow_legacy_frames.nil? ? self.class.allow_legacy_frames_from_env : allow_legacy_frames
      @send_seq = 0_u64
      @windows = Hash({Bytes, UInt8}, Window).new
      @activity = 0_u64
      @mu = Mutex.new
    end

    # Encrypts for delivery in `direction` as a version-3 frame. A fresh
    # (salt, seq) nonce is used for every message from one shared sequence
    # namespace. Raises OverflowError once the instance has sent 2^32-1
    # messages (restart with a fresh salt) and CryptoError if OpenSSL
    # fails.
    def encrypt(plaintext : Bytes, direction : UInt8 = DIRECTION_REQUEST) : Bytes
      validate_direction(direction)
      seq = next_send_seq
      nonce = build_nonce(@salt, seq)
      aad = build_aad(VERSION_V3, direction, @salt, seq)
      encrypt_aeada(plaintext, nonce, aad, seq)
    end

    # Decrypts a frame expected in `direction`. Returns nil when the tag
    # does not verify (wrong key, tampering, wrong direction), when the
    # frame is a replay or older than the replay window, or when the
    # frame is malformed. Pre-v3 frames (v2 routed here, and any frame
    # not starting 0x02/0x03 treated as legacy) are rejected outright
    # unless this receiver opted in via allow_legacy_frames /
    # TPDB_ALLOW_LEGACY_FRAMES=1 (R-09 / issue #219; see class docs).
    # Opted-in legacy frames carry no direction, so they are accepted
    # regardless of `direction` when their tag verifies.
    def decrypt(data : Bytes, direction : UInt8 = DIRECTION_REQUEST) : Bytes?
      validate_direction(direction)
      return nil if data.empty?
      return decrypt_v3(data, direction) if data[0] == VERSION_V3
      return nil unless @allow_legacy_frames
      data[0] == VERSION_V2 ? decrypt_v2(data, direction) : decrypt_legacy(data)
    end

    # Highest shared sequence used so far. The direction argument remains for
    # API compatibility; requests and replies now share one namespace.
    def send_sequence(direction : UInt8 = DIRECTION_REQUEST) : UInt64
      validate_direction(direction)
      @mu.synchronize { @send_seq }
    end

    # Number of replay windows currently tracked (diagnostics/tests).
    def window_count : Int32
      @mu.synchronize { @windows.size }
    end

    private def decrypt_v3(data : Bytes, direction : UInt8) : Bytes?
      return nil if data.size < HEADER_SIZE + TAG_SIZE

      salt = data[1, SALT_SIZE].dup
      seq = read_be(data, 1 + SALT_SIZE, SEQ_SIZE)
      return nil if seq == 0
      nonce = build_nonce(salt, seq)
      aad = build_aad(VERSION_V3, direction, salt, seq)
      plain = decrypt_aead(data[HEADER_SIZE..], nonce, aad)
      return nil unless plain
      return nil unless mark_received(salt, direction, seq)
      plain
    end

    # Version-2 frame (32-bit salt, 64-bit seq) from a not-yet-upgraded
    # peer. Only reached when the operator opted in (see #decrypt). Same
    # window/replay discipline as v3, keyed by its 4-byte salt.
    private def decrypt_v2(data : Bytes, direction : UInt8) : Bytes?
      return nil if data.size < HEADER_SIZE_V2 + TAG_SIZE

      salt = data[1, SALT_SIZE_V2].dup
      seq = read_be(data, 1 + SALT_SIZE_V2, SEQ_SIZE_V2)
      return nil if seq == 0
      nonce = build_nonce_v2(salt, seq)
      aad = build_aad(VERSION_V2, direction, salt, seq)
      plain = decrypt_aead(data[HEADER_SIZE_V2..], nonce, aad)
      return nil unless plain
      return nil unless mark_received(salt, direction, seq)
      plain
    end

    private def validate_direction(direction : UInt8) : Nil
      return if direction == DIRECTION_REQUEST || direction == DIRECTION_REPLY
      raise ArgumentError.new("invalid cipher direction #{direction}")
    end

    private def next_send_seq : UInt64
      @mu.synchronize do
        # The v3 nonce carries only the low 32 bits of the sequence. Refuse
        # to wrap into nonce reuse: the caller must restart (fresh salt)
        # long before an instance can plausibly send this many messages.
        if @send_seq >= UInt32::MAX.to_u64
          raise OverflowError.new("cipher sequence exhausted (2^32-1 messages under one salt); restart to install a fresh salt")
        end
        @send_seq += 1
        @send_seq
      end
    end

    private def mark_received(salt : Bytes, direction : UInt8, seq : UInt64) : Bool
      @mu.synchronize do
        key = {salt, direction}
        window = @windows[key]?
        unless window
          evict_oldest_window if @windows.size >= MAX_WINDOWS
          window = Window.new
          @windows[key] = window
        end
        @activity += 1
        window.touched = @activity
        window.mark(seq)
      end
    end

    # Caller holds @mu. Evicts the least-recently-active window.
    private def evict_oldest_window : Nil
      oldest_key : {Bytes, UInt8}? = nil
      oldest_touched = UInt64::MAX
      @windows.each do |k, w|
        if w.touched < oldest_touched
          oldest_touched = w.touched
          oldest_key = k
        end
      end
      @windows.delete(oldest_key.not_nil!) if oldest_key
    end

    # Version-3 nonce: SALT(8) || SEQ(4 BE) -- exactly the 12-byte nonce.
    private def build_nonce(salt : Bytes, seq : UInt64) : Bytes
      nonce = Bytes.new(NONCE_SIZE)
      salt.copy_to(nonce[0, SALT_SIZE])
      write_be(nonce, SALT_SIZE, seq, SEQ_SIZE)
      nonce
    end

    # Version-2 nonce: SALT(4) || SEQ(8 BE).
    private def build_nonce_v2(salt : Bytes, seq : UInt64) : Bytes
      nonce = Bytes.new(NONCE_SIZE)
      salt.copy_to(nonce[0, SALT_SIZE_V2])
      write_be(nonce, SALT_SIZE_V2, seq, SEQ_SIZE_V2)
      nonce
    end

    private def build_aad(version : UInt8, direction : UInt8, salt : Bytes, seq : UInt64) : Bytes
      seq_size = version == VERSION_V3 ? SEQ_SIZE : SEQ_SIZE_V2
      aad = Bytes.new(1 + 1 + salt.size + seq_size)
      aad[0] = version
      aad[1] = direction
      salt.copy_to(aad[2, salt.size])
      write_be(aad, 2 + salt.size, seq, seq_size)
      aad
    end

    private def read_be(data : Bytes, offset : Int32, size : Int32) : UInt64
      value = 0_u64
      size.times do |i|
        value = (value << 8) | data[offset + i].to_u64
      end
      value
    end

    private def write_be(bytes : Bytes, offset : Int32, value : UInt64, size : Int32) : Nil
      (size - 1).downto(0) do |i|
        bytes[offset + i] = ((value >> ((size - 1 - i) * 8)) & 0xff).to_u8
      end
      nil
    end

    # Every OpenSSL call that can fail is funnelled through here so a
    # zero/negative return raises instead of being silently ignored (the
    # pre-hardening code ignored init/ctrl/update returns entirely; only
    # CipherFinal on decrypt was checked).
    private def ossl!(ret : Int32, what : String) : Int32
      raise CryptoError.new("OpenSSL #{what} failed (ret=#{ret})") unless ret == 1
      ret
    end

    private def cipher_ctx : LibCrypto::EVP_CIPHER_CTX
      ctx = LibCrypto.evp_cipher_ctx_new
      raise CryptoError.new("OpenSSL EVP_CIPHER_CTX_new returned null") if ctx.null?
      ctx
    end

    # Shared EVP setup for both directions. `enc` is 1 to encrypt, 0 to
    # decrypt. Caller frees the context.
    private def cipher_init(ctx : LibCrypto::EVP_CIPHER_CTX, key : Bytes, nonce : Bytes, enc : Int32) : Nil
      ct = LibCrypto.evp_get_cipherbyname("chacha20-poly1305")
      raise CryptoError.new("OpenSSL EVP_get_cipherbyname returned null") if ct.null?
      ossl!(LibCrypto.evp_cipherinit_ex(ctx, ct, nil, nil, nil, enc), "CipherInit_ex")
      ossl!(LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_IVLEN, NONCE_SIZE, nil), "AEAD_SET_IVLEN")
      ossl!(LibCrypto.evp_cipherinit_ex(ctx, nil, nil, key.to_unsafe, nonce.to_unsafe, enc), "CipherInit_ex(key/iv)")
      ossl!(LibCrypto.evp_cipher_ctx_set_padding(ctx, 0), "set_padding")
    end

    private def feed_aad(ctx : LibCrypto::EVP_CIPHER_CTX, aad : Bytes) : Nil
      out_len = 0
      ossl!(LibCrypto.evp_cipherupdate(ctx, nil, pointerof(out_len), aad.to_unsafe, aad.size), "CipherUpdate(AAD)")
    end

    # body is plaintext; returns the full version-3 frame.
    private def encrypt_aeada(plaintext : Bytes, nonce : Bytes, aad : Bytes, seq : UInt64) : Bytes
      ctx = cipher_ctx
      begin
        cipher_init(ctx, @key, nonce, 1)
        feed_aad(ctx, aad)

        outbuf = Bytes.new(plaintext.size)
        outlen = 0
        if plaintext.size > 0
          ossl!(LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), plaintext.to_unsafe, plaintext.size), "CipherUpdate")
        end

        scratch = Bytes.new(1)
        scratch_len = 0
        ossl!(LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len)), "CipherFinal_ex")
        tag = Bytes.new(TAG_SIZE)
        ossl!(LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_GET_TAG, TAG_SIZE, tag.to_unsafe.as(Void*)), "AEAD_GET_TAG")

        result = Bytes.new(HEADER_SIZE + outlen + TAG_SIZE)
        result[0] = VERSION_V3
        nonce[0, SALT_SIZE].copy_to(result[1, SALT_SIZE])
        write_be(result, 1 + SALT_SIZE, seq, SEQ_SIZE)
        outbuf[0, outlen].copy_to(result[HEADER_SIZE, outlen]) if outlen > 0
        tag.copy_to(result[HEADER_SIZE + outlen, TAG_SIZE])
        result
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    end

    # body is ciphertext || tag, with the version header already stripped.
    private def decrypt_aead(body : Bytes, nonce : Bytes, aad : Bytes) : Bytes?
      ciphertext_len = body.size - TAG_SIZE
      ciphertext = body[0, ciphertext_len]
      tag = body[ciphertext_len, TAG_SIZE].dup

      ctx = cipher_ctx
      begin
        cipher_init(ctx, @key, nonce, 0)
        feed_aad(ctx, aad)

        outbuf = Bytes.new(ciphertext_len)
        outlen = 0
        if ciphertext_len > 0
          ossl!(LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), ciphertext.to_unsafe, ciphertext.size), "CipherUpdate")
        end

        ossl!(LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_TAG, TAG_SIZE, tag.to_unsafe.as(Void*)), "AEAD_SET_TAG")
        scratch = Bytes.new(1)
        scratch_len = 0
        ret = LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len))
        return nil unless ret == 1

        outbuf[0, outlen]
      rescue CryptoError
        nil
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    end

    # Legacy pre-#97 format: random nonce, no AAD, no replay protection.
    # Accepted on decrypt only, for rolling upgrades, and only behind the
    # explicit opt-in (#decrypt); never emitted. Scheduled for removal
    # once no supported peer emits it (see class docs).
    private def decrypt_legacy(data : Bytes) : Bytes?
      return nil if data.size < NONCE_SIZE + TAG_SIZE

      nonce = data[0, NONCE_SIZE]
      ciphertext_len = data.size - NONCE_SIZE - TAG_SIZE
      ciphertext = data[NONCE_SIZE, ciphertext_len]
      tag = data[NONCE_SIZE + ciphertext_len, TAG_SIZE].dup

      ctx = cipher_ctx
      begin
        cipher_init(ctx, @key, nonce, 0)

        outbuf = Bytes.new(ciphertext_len)
        outlen = 0
        if ciphertext_len > 0
          ossl!(LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), ciphertext.to_unsafe, ciphertext.size), "CipherUpdate")
        end

        ossl!(LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_TAG, TAG_SIZE, tag.to_unsafe.as(Void*)), "AEAD_SET_TAG")
        scratch = Bytes.new(1)
        scratch_len = 0
        ret = LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len))
        return nil unless ret == 1

        outbuf[0, outlen]
      rescue CryptoError
        nil
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    end
  end
end
