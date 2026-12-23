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
  # Version 2 wire layout:
  #   VERSION(1) || SALT(4) || SEQ(8, big-endian) || ciphertext || tag(16)
  #
  # Nonce (96-bit) = SALT || SEQ. SALT is a random 32-bit value generated
  # once per Cipher instance; SEQ is a per-direction monotonic counter
  # starting at 1. A peer restart therefore picks a fresh salt and cannot
  # reuse a (key, nonce) pair with any peer that saw the old instance,
  # except with negligible 2^-32 salt-collision probability.
  #
  # AAD = VERSION || direction || SALT || SEQ, fed to EVP before the
  # ciphertext. The direction byte separates RPC requests from replies,
  # so a captured request cannot be reflected back to its sender as a
  # reply (or vice versa): the tag will not verify under the other
  # direction's AAD. Each call site states the direction it expects.
  #
  # Replay protection: an IPsec-style sliding window of 128 sequence
  # numbers is kept per (SALT, direction). Keying by the sender's salt
  # is what makes this work cluster-wide: every node has its own salt,
  # so interleaved RPCs from different peers (fresh TCP connection per
  # RPC, freely reordered across connections) land in different windows
  # and never false-reject each other, while a replay of one peer's frame
  # hits that peer's window. Out-of-order delivery within the window is
  # accepted; exact replays and seqs older than the window are rejected.
  # The window is advanced only after the AEAD tag verifies, so forged
  # packets cannot poison it.
  #
  # Mixed-version tolerance: a frame not starting with VERSION_V2 is
  # treated as the legacy pre-#97 format (nonce[12] || ct || tag[16],
  # random nonce, no AAD, no replay protection) and decrypted if its tag
  # verifies, so a rolling upgrade from an old peer keeps working. Remove
  # the legacy path once all peers run this version: until then a captured
  # *legacy* frame can still be replayed (v2 frames cannot). Conversely a
  # legacy frame whose random nonce starts with 0x02 is misparsed as v2
  # and dropped; probability 1/256 per message and Raft retries the RPC.
  # A v2 frame sent to an old peer fails its tag check and is dropped the
  # same way, so mixed clusters degrade to retries until peers upgrade.
  #
  # This is a class (not a struct) because the send counters and receive
  # windows are shared mutable state: RaftNode holds one Cipher and calls
  # it from many fibers. All mutable state is serialized by one mutex.
  class Cipher
    TAG_SIZE          = 16
    NONCE_SIZE        = 12
    KEY_SIZE          = 32
    SALT_SIZE         = 4
    SEQ_SIZE          = 8
    HEADER_SIZE       = 1 + SALT_SIZE + SEQ_SIZE
    VERSION_V2        = 0x02_u8
    WINDOW_SIZE       = 128
    DIRECTION_REQUEST = 0x01_u8
    DIRECTION_REPLY   = 0x02_u8

    # One sender's replay window for one direction. Bit (WINDOW_SIZE-1)
    # is the highest seq seen; bit (WINDOW_SIZE-1-diff) is seq
    # (highest - diff). Guarded by the owning Cipher's mutex.
    private class Window
      property highest : UInt64 = 0_u64
      property bits : UInt128 = 0_u128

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

    def self.from_hex(hex : String) : Cipher
      raise ArgumentError.new("TPDB_REPLICATION_KEY must be 64 hex chars (32 bytes), got #{hex.size} chars") unless hex.size == 64
      new(hex.hexbytes)
    end

    def initialize(@key : Bytes, @salt : Bytes = Random::Secure.random_bytes(SALT_SIZE))
      raise ArgumentError.new("cipher key must be #{KEY_SIZE} bytes, got #{@key.size}") unless @key.size == KEY_SIZE
      raise ArgumentError.new("cipher salt must be #{SALT_SIZE} bytes, got #{@salt.size}") unless @salt.size == SALT_SIZE
      @salt = @salt.dup
      @send_seq_request = 0_u64
      @send_seq_reply = 0_u64
      @windows = Hash({Bytes, UInt8}, Window).new
      @mu = Mutex.new
    end

    # Encrypts for delivery in `direction`. A fresh (salt, seq) nonce is
    # used for every message; seq increases monotonically per direction.
    def encrypt(plaintext : Bytes, direction : UInt8 = DIRECTION_REQUEST) : Bytes
      validate_direction(direction)
      seq = next_send_seq(direction)
      nonce = build_nonce(@salt, seq)
      aad = build_aad(direction, @salt, seq)
      encrypt_aeada(plaintext, nonce, aad, seq)
    end

    # Decrypts a frame expected in `direction`. Returns nil when the tag
    # does not verify (wrong key, tampering, wrong direction), when the
    # frame is a replay or older than the replay window, or when the
    # frame is malformed. Legacy frames (see class docs) carry no
    # direction, so they are accepted regardless of `direction` when
    # their tag verifies.
    def decrypt(data : Bytes, direction : UInt8 = DIRECTION_REQUEST) : Bytes?
      validate_direction(direction)
      return nil if data.empty?
      return decrypt_legacy(data) unless data[0] == VERSION_V2
      return nil if data.size < HEADER_SIZE + TAG_SIZE

      salt = data[1, SALT_SIZE].dup
      seq = read_u64_be(data, 1 + SALT_SIZE)
      return nil if seq == 0
      nonce = build_nonce(salt, seq)
      aad = build_aad(direction, salt, seq)
      plain = decrypt_aead(data[HEADER_SIZE..], nonce, aad)
      return nil unless plain
      return nil unless mark_received(salt, direction, seq)
      plain
    end

    # Highest sequence used so far when sending in `direction` (0 if none).
    def send_sequence(direction : UInt8) : UInt64
      validate_direction(direction)
      @mu.synchronize do
        direction == DIRECTION_REQUEST ? @send_seq_request : @send_seq_reply
      end
    end

    private def validate_direction(direction : UInt8) : Nil
      return if direction == DIRECTION_REQUEST || direction == DIRECTION_REPLY
      raise ArgumentError.new("invalid cipher direction #{direction}")
    end

    private def next_send_seq(direction : UInt8) : UInt64
      @mu.synchronize do
        if direction == DIRECTION_REQUEST
          @send_seq_request += 1
          raise OverflowError.new("cipher request sequence exhausted") if @send_seq_request == 0_u64
          @send_seq_request
        else
          @send_seq_reply += 1
          raise OverflowError.new("cipher reply sequence exhausted") if @send_seq_reply == 0_u64
          @send_seq_reply
        end
      end
    end

    private def mark_received(salt : Bytes, direction : UInt8, seq : UInt64) : Bool
      @mu.synchronize do
        key = {salt, direction}
        window = @windows[key] ||= Window.new
        window.mark(seq)
      end
    end

    private def build_nonce(salt : Bytes, seq : UInt64) : Bytes
      nonce = Bytes.new(NONCE_SIZE)
      salt.copy_to(nonce[0, SALT_SIZE])
      write_u64_be(nonce, SALT_SIZE, seq)
      nonce
    end

    private def build_aad(direction : UInt8, salt : Bytes, seq : UInt64) : Bytes
      aad = Bytes.new(1 + 1 + SALT_SIZE + SEQ_SIZE)
      aad[0] = VERSION_V2
      aad[1] = direction
      salt.copy_to(aad[2, SALT_SIZE])
      write_u64_be(aad, 2 + SALT_SIZE, seq)
      aad
    end

    private def read_u64_be(data : Bytes, offset : Int32) : UInt64
      value = 0_u64
      SEQ_SIZE.times do |i|
        value = (value << 8) | data[offset + i].to_u64
      end
      value
    end

    private def write_u64_be(bytes : Bytes, offset : Int32, value : UInt64) : Nil
      (SEQ_SIZE - 1).downto(0) do |i|
        bytes[offset + i] = ((value >> ((SEQ_SIZE - 1 - i) * 8)) & 0xff).to_u8
      end
      nil
    end

    # body is ciphertext || tag, with the v2 header already stripped.
    private def encrypt_aeada(plaintext : Bytes, nonce : Bytes, aad : Bytes, seq : UInt64) : Bytes
      ctx = LibCrypto.evp_cipher_ctx_new
      begin
        ct = LibCrypto.evp_get_cipherbyname("chacha20-poly1305")
        LibCrypto.evp_cipherinit_ex(ctx, ct, nil, nil, nil, 1)
        LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_IVLEN, NONCE_SIZE, nil)
        LibCrypto.evp_cipherinit_ex(ctx, nil, nil, @key.to_unsafe, nonce.to_unsafe, 1)
        LibCrypto.evp_cipher_ctx_set_padding(ctx, 0)
        feed_aad(ctx, aad)

        outbuf = Bytes.new(plaintext.size)
        outlen = 0
        if plaintext.size > 0
          LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), plaintext.to_unsafe, plaintext.size)
        end

        scratch = Bytes.new(1)
        scratch_len = 0
        LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len))
        tag = Bytes.new(TAG_SIZE)
        LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_GET_TAG, TAG_SIZE, tag.to_unsafe.as(Void*))

        result = Bytes.new(HEADER_SIZE + outlen + TAG_SIZE)
        result[0] = VERSION_V2
        nonce[0, SALT_SIZE].copy_to(result[1, SALT_SIZE])
        write_u64_be(result, 1 + SALT_SIZE, seq)
        outbuf[0, outlen].copy_to(result[HEADER_SIZE, outlen]) if outlen > 0
        tag.copy_to(result[HEADER_SIZE + outlen, TAG_SIZE])
        result
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    end

    private def decrypt_aead(body : Bytes, nonce : Bytes, aad : Bytes) : Bytes?
      ciphertext_len = body.size - TAG_SIZE
      ciphertext = body[0, ciphertext_len]
      tag = body[ciphertext_len, TAG_SIZE].dup

      ctx = LibCrypto.evp_cipher_ctx_new
      begin
        ct = LibCrypto.evp_get_cipherbyname("chacha20-poly1305")
        LibCrypto.evp_cipherinit_ex(ctx, ct, nil, nil, nil, 0)
        LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_IVLEN, NONCE_SIZE, nil)
        LibCrypto.evp_cipherinit_ex(ctx, nil, nil, @key.to_unsafe, nonce.to_unsafe, 0)
        LibCrypto.evp_cipher_ctx_set_padding(ctx, 0)
        feed_aad(ctx, aad)

        outbuf = Bytes.new(ciphertext_len)
        outlen = 0
        if ciphertext_len > 0
          LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), ciphertext.to_unsafe, ciphertext.size)
        end

        LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_TAG, TAG_SIZE, tag.to_unsafe.as(Void*))
        scratch = Bytes.new(1)
        scratch_len = 0
        ret = LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len))
        return nil unless ret == 1

        outbuf[0, outlen]
      rescue
        nil
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    end

    private def feed_aad(ctx : LibCrypto::EVP_CIPHER_CTX, aad : Bytes) : Nil
      out_len = 0
      LibCrypto.evp_cipherupdate(ctx, nil, pointerof(out_len), aad.to_unsafe, aad.size)
      nil
    end

    # Legacy pre-#97 format: random nonce, no AAD, no replay protection.
    # Accepted on decrypt only, for rolling upgrades; never emitted.
    private def decrypt_legacy(data : Bytes) : Bytes?
      return nil if data.size < NONCE_SIZE + TAG_SIZE

      nonce = data[0, NONCE_SIZE]
      ciphertext_len = data.size - NONCE_SIZE - TAG_SIZE
      ciphertext = data[NONCE_SIZE, ciphertext_len]
      tag = data[NONCE_SIZE + ciphertext_len, TAG_SIZE].dup

      ctx = LibCrypto.evp_cipher_ctx_new
      begin
        ct = LibCrypto.evp_get_cipherbyname("chacha20-poly1305")
        LibCrypto.evp_cipherinit_ex(ctx, ct, nil, nil, nil, 0)
        LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_IVLEN, NONCE_SIZE, nil)
        LibCrypto.evp_cipherinit_ex(ctx, nil, nil, @key.to_unsafe, nonce.to_unsafe, 0)
        LibCrypto.evp_cipher_ctx_set_padding(ctx, 0)

        outbuf = Bytes.new(ciphertext_len)
        outlen = 0
        if ciphertext_len > 0
          LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), ciphertext.to_unsafe, ciphertext.size)
        end

        LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_TAG, TAG_SIZE, tag.to_unsafe.as(Void*))
        scratch = Bytes.new(1)
        scratch_len = 0
        ret = LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len))
        return nil unless ret == 1

        outbuf[0, outlen]
      rescue
        nil
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    end
  end
end
