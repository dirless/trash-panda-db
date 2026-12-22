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

  def test_output_length_is_plaintext_nonce_tag
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    c = Cipher.new(key)
    plain = "test".to_slice
    assert_equal plain.size + Cipher::NONCE_SIZE + Cipher::TAG_SIZE, c.encrypt(plain).size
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
end

