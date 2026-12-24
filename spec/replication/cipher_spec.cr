require "../spec_helper"
require "../../src/trash_panda_db/replication/cipher"

include TrashPandaDB::Replication

class CipherTest < TPDBTest
  def test_round_trips_plaintext
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    plain = "hello, raft transport encryption!".to_slice
    assert_equal "hello, raft transport encryption!", String.new(c.decrypt(c.encrypt(plain)).not_nil!)
  end

  def test_produces_a_fresh_nonce_each_call_ciphertexts_differ
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    plain = "same message".to_slice
    refute_equal c.encrypt(plain), c.encrypt(plain)
  end

  def test_output_length_is_plaintext_header_tag
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    plain = "test".to_slice
    assert_equal plain.size + Cipher::HEADER_SIZE + Cipher::TAG_SIZE, c.encrypt(plain).size
  end

  def test_returns_nil_when_the_tag_is_tampered
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    enc = c.encrypt("secret".to_slice)
    enc[-1] ^= 0xff
    assert_nil c.decrypt(enc)
  end

  def test_returns_nil_when_the_ciphertext_body_is_tampered
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    enc = c.encrypt("secret".to_slice)
    enc[Cipher::NONCE_SIZE] ^= 0x01
    assert_nil c.decrypt(enc)
  end

  def test_returns_nil_for_data_shorter_than_nonce_tag
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    assert_nil c.decrypt(Bytes.new(Cipher::NONCE_SIZE + Cipher::TAG_SIZE - 1))
  end

  def test_returns_nil_when_decrypted_with_the_wrong_key
    key1 = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    key2 = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    enc = Cipher.new(key1).encrypt("secret".to_slice)
    assert_nil Cipher.new(key2).decrypt(enc)
  end

  def test_accepts_a_64_char_hex_key_via_from_hex
    hex = "deadbeef" * 8
    c = Cipher.from_hex(hex)
    plain = "hex key test".to_slice
    assert_equal "hex key test", String.new(c.decrypt(c.encrypt(plain)).not_nil!)
  end

  def test_raises_on_hex_key_with_wrong_length
    assert_raises(ArgumentError) { Cipher.from_hex("aa" * 31) }
    assert_raises(ArgumentError) { Cipher.from_hex("aa" * 33) }
  end

  def test_raises_on_key_with_wrong_byte_length
    assert_raises(ArgumentError) { Cipher.new(Bytes.new(16)) }
  end

  def test_round_trips_an_empty_message
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    plain = Bytes.empty
    assert_equal 0, c.decrypt(c.encrypt(plain)).not_nil!.size
  end

  def test_wire_format_is_version_salt_seq_ciphertext_tag
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    # Version-3 salt is 64 bits (C-05 residual: the v2 32-bit salt had only
    # a 2^-32 restart-collision space).
    salt = Bytes[0xde, 0xad, 0xbe, 0xef, 0xca, 0xfe, 0xba, 0xbe]
    sender = Cipher.new(key, salt)
    plain = "wire".to_slice
    enc = sender.encrypt(plain)
    assert_equal Cipher::VERSION_V3, enc[0]
    assert_equal salt, enc[1, Cipher::SALT_SIZE]
    seq = enc[9, 4] # 1 (version) + 8 (salt): 32-bit big-endian sequence
    assert_equal Bytes[0, 0, 0, 1], seq
    assert_equal Cipher::HEADER_SIZE + plain.size + Cipher::TAG_SIZE, enc.size
    # Second message in the same direction advances the counter.
    enc2 = sender.encrypt(plain)
    assert_equal Bytes[0, 0, 0, 2], enc2[9, 4]
  end

  def test_request_and_reply_sequences_share_one_nonce_namespace
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    salt = Bytes[0x01_u8, 0x02_u8, 0x03_u8, 0x04_u8, 0x05_u8, 0x06_u8, 0x07_u8, 0x08_u8]
    sender = Cipher.new(key, salt)
    req = sender.encrypt("req".to_slice, Cipher::DIRECTION_REQUEST)
    rep = sender.encrypt("rep".to_slice, Cipher::DIRECTION_REPLY)
    assert_equal Bytes[0, 0, 0, 1], req[9, 4]
    assert_equal Bytes[0, 0, 0, 2], rep[9, 4]
  end

  def test_default_salt_is_64_bit
    c = Cipher.new(Random::Secure.random_bytes(Cipher::KEY_SIZE))
    assert_equal 8, Cipher::SALT_SIZE
    assert_equal Cipher::SALT_SIZE, c.salt.size
  end

  # A version-2 frame (32-bit salt, 64-bit seq, nonce = SALT||SEQ, AAD with
  # version 2) from a not-yet-upgraded peer decrypts and is replay-
  # protected, keyed by its 4-byte salt -- but only behind the explicit
  # opt-in (R-09 / issue #219); the default receiver rejects it.
  def test_decrypts_a_version2_frame_for_rolling_upgrade
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    salt = Bytes[0x0a_u8, 0x0b_u8, 0x0c_u8, 0x0d_u8]
    frame = v2_encrypt(key, salt, 7_u64, "v2-hello".to_slice, Cipher::DIRECTION_REQUEST)
    receiver = Cipher.new(key, allow_legacy_frames: true)
    assert_equal "v2-hello", String.new(receiver.decrypt(frame).not_nil!)
    assert_nil receiver.decrypt(frame.dup) # replay-protected like v3
    assert_nil receiver.decrypt(v2_encrypt(key, salt, 9_u64, "x".to_slice, Cipher::DIRECTION_REPLY))
  end

  # R-09 / issue #219: pre-v3 frames are rejected by default; only an
  # explicit opt-in (constructor flag or TPDB_ALLOW_LEGACY_FRAMES=1)
  # admits them. v3 is unaffected either way.
  def test_pre_v3_frames_rejected_by_default_and_accepted_with_opt_in
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    salt_v2 = Bytes[0x0a_u8, 0x0b_u8, 0x0c_u8, 0x0d_u8]
    v2_frame = v2_encrypt(key, salt_v2, 7_u64, "v2-hello".to_slice, Cipher::DIRECTION_REQUEST)
    legacy_frame = legacy_encrypt(key, "legacy".to_slice)
    sender = Cipher.new(key)
    v3_frame = sender.encrypt("v3-hello".to_slice)
    # Default (env unset -- ensure it in case the runner exports it):
    # both pre-v3 frames dropped, v3 still accepted.
    with_allow_legacy_env(nil) do
      receiver = Cipher.new(key)
      refute receiver.allow_legacy_frames
      assert_nil receiver.decrypt(v2_frame.dup)
      assert_nil receiver.decrypt(legacy_frame.dup)
      assert_equal "v3-hello", String.new(receiver.decrypt(v3_frame.dup).not_nil!)
    end
    # Explicit env opt-in opens the gate for a default-constructed Cipher.
    with_allow_legacy_env("1") do
      receiver = Cipher.new(key)
      assert receiver.allow_legacy_frames
      assert_equal "v2-hello", String.new(receiver.decrypt(v2_frame.dup).not_nil!)
      assert_equal "legacy", String.new(receiver.decrypt(legacy_frame.dup).not_nil!)
    end
    # Any other env value keeps the gate closed.
    with_allow_legacy_env("true") do
      receiver = Cipher.new(key)
      refute receiver.allow_legacy_frames
      assert_nil receiver.decrypt(v2_frame.dup)
    end
    # An explicit false overrides even an opting-in environment.
    with_allow_legacy_env("1") do
      receiver = Cipher.new(key, allow_legacy_frames: false)
      refute receiver.allow_legacy_frames
      assert_nil receiver.decrypt(legacy_frame.dup)
    end
    # from_hex honors the same env default.
    with_allow_legacy_env("1") do
      assert Cipher.from_hex(key.hexstring).allow_legacy_frames
    end
  end

  def test_tampered_version3_salt_header_fails
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    enc = sender.encrypt("secret".to_slice)
    enc[3] ^= 0x01 # inside the 8-byte salt: breaks nonce and AAD
    assert_nil receiver.decrypt(enc)
  end

  # The replay-window table is bounded: a flood of distinct valid salts
  # evicts the least-recently-active windows instead of growing without
  # limit, while the most recent sender stays replay-protected.
  def test_replay_windows_are_bounded_and_evict_oldest
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    receiver = Cipher.new(key)
    frames = [] of Bytes
    (Cipher::MAX_WINDOWS + 50).times do
      frames << Cipher.new(key).encrypt("flood".to_slice)
    end
    frames.each { |f| assert receiver.decrypt(f) }
    assert_equal Cipher::MAX_WINDOWS, receiver.window_count
    # The newest sender's window survived eviction: its replay is rejected.
    assert_nil receiver.decrypt(frames.last.dup)
  end

  def test_rejects_an_exact_replay
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    enc = sender.encrypt("once".to_slice)
    assert_equal "once", String.new(receiver.decrypt(enc).not_nil!)
    assert_nil receiver.decrypt(enc.dup)
  end

  def test_accepts_out_of_order_within_the_window_but_rejects_seen_seqs
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    frames = Array.new(5) { |i| sender.encrypt("msg#{i}".to_slice) }
    # Deliver 3, 1, 5, 2, 4 (seqs 4, 2, 5, 3, 1): all fresh, all accepted.
    [2, 0, 4, 1, 3].each do |i|
      assert_equal "msg#{i}", String.new(receiver.decrypt(frames[i]).not_nil!)
    end
    # Every one of them again is a replay.
    frames.each { |f| assert_nil receiver.decrypt(f.dup) }
  end

  def test_rejects_seqs_older_than_the_window
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    first = sender.encrypt("old".to_slice)
    assert receiver.decrypt(first)
    # Advance the stream well past the window (128) with fresh messages.
    (Cipher::WINDOW_SIZE + 10).times { sender.encrypt("pad".to_slice) }
    latest = sender.encrypt("new".to_slice)
    assert receiver.decrypt(latest)
    assert_nil receiver.decrypt(first.dup)
  end

  def test_wrong_direction_fails_tag_verification
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    enc = sender.encrypt("req".to_slice, Cipher::DIRECTION_REQUEST)
    # A request reflected back as a reply must not verify (AAD binding).
    assert_nil receiver.decrypt(enc.dup, Cipher::DIRECTION_REPLY)
    # The failed attempt must not poison the window: correct direction works.
    assert_equal "req", String.new(receiver.decrypt(enc, Cipher::DIRECTION_REQUEST).not_nil!)
    # And a genuine reply round-trips in the other direction.
    rep = sender.encrypt("rep".to_slice, Cipher::DIRECTION_REPLY)
    assert_equal "rep", String.new(receiver.decrypt(rep, Cipher::DIRECTION_REPLY).not_nil!)
    assert_nil receiver.decrypt(rep.dup, Cipher::DIRECTION_REQUEST)
  end

  def test_distinct_senders_do_not_share_a_replay_window
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    alice = Cipher.new(key)
    bob = Cipher.new(key)
    receiver = Cipher.new(key)
    # Same seq (1) from two different senders (different salts): both accepted.
    alice_frame = alice.encrypt("from alice".to_slice)
    bob_frame = bob.encrypt("from bob".to_slice)
    assert receiver.decrypt(alice_frame)
    assert receiver.decrypt(bob_frame)
    # Replays of each are still rejected individually.
    assert_nil receiver.decrypt(alice_frame.dup)
    assert_nil receiver.decrypt(bob_frame.dup)
  end

  def test_tampered_seq_header_fails
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    enc = sender.encrypt("secret".to_slice)
    enc[12] ^= 0x01 # last seq byte (header is 13 bytes in v3): breaks nonce and AAD
    assert_nil receiver.decrypt(enc)
  end

  def test_decrypts_a_legacy_frame_for_rolling_upgrade
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    # Legacy frames (no replay protection, forever replayable) are only
    # accepted behind the explicit opt-in (R-09 / issue #219).
    receiver = Cipher.new(key, allow_legacy_frames: true)
    legacy = legacy_encrypt(key, "legacy".to_slice)
    assert_equal "legacy", String.new(receiver.decrypt(legacy).not_nil!)
  end

  def test_rejects_zero_seq_and_unknown_version_frames
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    enc = sender.encrypt("secret".to_slice)
    zeroed = enc.dup
    (1 + Cipher::SALT_SIZE).upto(1 + Cipher::SALT_SIZE + Cipher::SEQ_SIZE - 1) { |i| zeroed[i] = 0 }
    assert_nil receiver.decrypt(zeroed)
    assert_nil receiver.decrypt(Bytes[0x7f] + enc[1..])
  end

  def test_raises_on_invalid_direction
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    assert_raises(ArgumentError) { c.encrypt("x".to_slice, 0x09_u8) }
    assert_raises(ArgumentError) { c.decrypt(Bytes.new(40), 0x09_u8) }
  end

  # Sets/clears TPDB_ALLOW_LEGACY_FRAMES for the block, restoring the
  # runner's value afterwards (nil deletes it).
  private def with_allow_legacy_env(value : String?, &) : Nil
    old = ENV[Cipher::ALLOW_LEGACY_FRAMES_ENV]?
    begin
      if value
        ENV[Cipher::ALLOW_LEGACY_FRAMES_ENV] = value
      else
        ENV.delete(Cipher::ALLOW_LEGACY_FRAMES_ENV)
      end
      yield
    ensure
      if old
        ENV[Cipher::ALLOW_LEGACY_FRAMES_ENV] = old
      else
        ENV.delete(Cipher::ALLOW_LEGACY_FRAMES_ENV)
      end
    end
    nil
  end

  # Version-2 frame construction (32-bit salt, 64-bit seq), to pin the
  # rolling-upgrade tolerance in Cipher#decrypt.
  private def v2_encrypt(key : Bytes, salt : Bytes, seq : UInt64, plaintext : Bytes, direction : UInt8) : Bytes
    nonce = Bytes.new(Cipher::NONCE_SIZE)
    salt.copy_to(nonce[0, Cipher::SALT_SIZE_V2])
    Cipher::SEQ_SIZE_V2.times do |i|
      nonce[Cipher::SALT_SIZE_V2 + i] = ((seq >> ((Cipher::SEQ_SIZE_V2 - 1 - i) * 8)) & 0xff).to_u8
    end
    aad = Bytes.new(1 + 1 + Cipher::SALT_SIZE_V2 + Cipher::SEQ_SIZE_V2)
    aad[0] = Cipher::VERSION_V2
    aad[1] = direction
    salt.copy_to(aad[2, Cipher::SALT_SIZE_V2])
    Cipher::SEQ_SIZE_V2.times do |i|
      aad[2 + Cipher::SALT_SIZE_V2 + i] = ((seq >> ((Cipher::SEQ_SIZE_V2 - 1 - i) * 8)) & 0xff).to_u8
    end
    ctx = LibCrypto.evp_cipher_ctx_new
    begin
      ct = LibCrypto.evp_get_cipherbyname("chacha20-poly1305")
      LibCrypto.evp_cipherinit_ex(ctx, ct, nil, nil, nil, 1)
      LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_IVLEN, Cipher::NONCE_SIZE, nil)
      LibCrypto.evp_cipherinit_ex(ctx, nil, nil, key.to_unsafe, nonce.to_unsafe, 1)
      LibCrypto.evp_cipher_ctx_set_padding(ctx, 0)
      out_len = 0
      LibCrypto.evp_cipherupdate(ctx, nil, pointerof(out_len), aad.to_unsafe, aad.size)
      outbuf = Bytes.new(plaintext.size)
      outlen = 0
      if plaintext.size > 0
        LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), plaintext.to_unsafe, plaintext.size)
      end
      scratch = Bytes.new(1)
      scratch_len = 0
      LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len))
      tag = Bytes.new(Cipher::TAG_SIZE)
      LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_GET_TAG, Cipher::TAG_SIZE, tag.to_unsafe.as(Void*))
      result = Bytes.new(Cipher::HEADER_SIZE_V2 + outlen + Cipher::TAG_SIZE)
      result[0] = Cipher::VERSION_V2
      salt.copy_to(result[1, Cipher::SALT_SIZE_V2])
      Cipher::SEQ_SIZE_V2.times do |i|
        result[1 + Cipher::SALT_SIZE_V2 + i] = ((seq >> ((Cipher::SEQ_SIZE_V2 - 1 - i) * 8)) & 0xff).to_u8
      end
      outbuf[0, outlen].copy_to(result[Cipher::HEADER_SIZE_V2, outlen]) if outlen > 0
      tag.copy_to(result[Cipher::HEADER_SIZE_V2 + outlen, Cipher::TAG_SIZE])
      result
    ensure
      LibCrypto.evp_cipher_ctx_free(ctx)
    end
  end

  # Pre-#97 frame construction (random nonce prefix, no AAD), to pin the
  # rolling-upgrade tolerance in Cipher#decrypt.
  private def legacy_encrypt(key : Bytes, plaintext : Bytes) : Bytes
    nonce = Random::Secure.random_bytes(Cipher::NONCE_SIZE)
    nonce[0] = 0x11_u8 # keep clear of VERSION_V2 so the test is deterministic
    ctx = LibCrypto.evp_cipher_ctx_new
    begin
      ct = LibCrypto.evp_get_cipherbyname("chacha20-poly1305")
      LibCrypto.evp_cipherinit_ex(ctx, ct, nil, nil, nil, 1)
      LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_SET_IVLEN, Cipher::NONCE_SIZE, nil)
      LibCrypto.evp_cipherinit_ex(ctx, nil, nil, key.to_unsafe, nonce.to_unsafe, 1)
      LibCrypto.evp_cipher_ctx_set_padding(ctx, 0)
      outbuf = Bytes.new(plaintext.size)
      outlen = 0
      if plaintext.size > 0
        LibCrypto.evp_cipherupdate(ctx, outbuf.to_unsafe, pointerof(outlen), plaintext.to_unsafe, plaintext.size)
      end
      scratch = Bytes.new(1)
      scratch_len = 0
      LibCrypto.evp_cipherfinal_ex(ctx, scratch.to_unsafe, pointerof(scratch_len))
      tag = Bytes.new(Cipher::TAG_SIZE)
      LibCrypto.evp_cipher_ctx_ctrl(ctx, LibCrypto::EVP_CTRL_AEAD_GET_TAG, Cipher::TAG_SIZE, tag.to_unsafe.as(Void*))
      result = Bytes.new(Cipher::NONCE_SIZE + outlen + Cipher::TAG_SIZE)
      nonce.copy_to(result[0, Cipher::NONCE_SIZE])
      outbuf[0, outlen].copy_to(result[Cipher::NONCE_SIZE, outlen]) if outlen > 0
      tag.copy_to(result[Cipher::NONCE_SIZE + outlen, Cipher::TAG_SIZE])
      result
    ensure
      LibCrypto.evp_cipher_ctx_free(ctx)
    end
  end
end
