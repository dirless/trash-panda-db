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
    salt = Bytes[0xde, 0xad, 0xbe, 0xef]
    sender = Cipher.new(key, salt)
    plain = "wire".to_slice
    enc = sender.encrypt(plain)
    assert_equal Cipher::VERSION_V2, enc[0]
    assert_equal salt, enc[1, Cipher::SALT_SIZE]
    seq = enc[5, 8]
    assert_equal Bytes[0, 0, 0, 0, 0, 0, 0, 1], seq
    assert_equal Cipher::HEADER_SIZE + plain.size + Cipher::TAG_SIZE, enc.size
    # Second message in the same direction advances the counter.
    enc2 = sender.encrypt(plain)
    assert_equal Bytes[0, 0, 0, 0, 0, 0, 0, 2], enc2[5, 8]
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
    enc[12] ^= 0x01 # last seq byte: breaks both nonce and AAD
    assert_nil receiver.decrypt(enc)
  end

  def test_tampered_salt_header_fails
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    enc = sender.encrypt("secret".to_slice)
    enc[2] ^= 0x01
    assert_nil receiver.decrypt(enc)
  end

  def test_decrypts_a_legacy_frame_for_rolling_upgrade
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    receiver = Cipher.new(key)
    legacy = legacy_encrypt(key, "legacy".to_slice)
    assert_equal "legacy", String.new(receiver.decrypt(legacy).not_nil!)
  end

  def test_rejects_zero_seq_and_unknown_version_frames
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    sender = Cipher.new(key)
    receiver = Cipher.new(key)
    enc = sender.encrypt("secret".to_slice)
    zeroed = enc.dup
    (1 + Cipher::SALT_SIZE).upto(1 + Cipher::SALT_SIZE + 7) { |i| zeroed[i] = 0 }
    assert_nil receiver.decrypt(zeroed)
    assert_nil receiver.decrypt(Bytes[0x7f] + enc[1..])
  end

  def test_raises_on_invalid_direction
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    assert_raises(ArgumentError) { c.encrypt("x".to_slice, 0x09_u8) }
    assert_raises(ArgumentError) { c.decrypt(Bytes.new(40), 0x09_u8) }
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
