# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule RlpTest do
  use ExUnit.Case

  test "short list" do
    {public, private} = Secp256k1.generate()
    random = "hello world"

    term = [public, private, random]
    bin = Rlp.encode!(term)
    assert term == Rlp.decode!(bin)

    term = [public, private, [random]]
    bin = Rlp.encode!(term)
    assert term == Rlp.decode!(bin)

    term = List.duplicate(random, 1000)
    bin = Rlp.encode!(term)
    assert term == Rlp.decode!(bin)
  end

  test "strings" do
    short = "hello world"
    long = String.duplicate(short, 1000)

    term = [long]
    bin = Rlp.encode!(term)
    assert term == Rlp.decode!(bin)

    term = long
    bin = Rlp.encode!(term)
    assert term == Rlp.decode!(bin)

    term = [short]
    bin = Rlp.encode!(term)
    assert term == Rlp.decode!(bin)

    term = short
    bin = Rlp.encode!(term)
    assert term == Rlp.decode!(bin)
  end

  test "0 - 256" do
    for n <- 0..256 do
      list = List.duplicate([], n)
      assert Rlp.decode!(Rlp.encode!(list)) == list

      bin = String.duplicate("_", n)
      assert Rlp.decode!(Rlp.encode!(bin)) == bin
    end
  end

  test "nil, 0" do
    in_term = [0, <<0>>, nil, ""]
    out_term = ["", <<0>>, "", ""]
    assert out_term == Rlp.decode!(Rlp.encode!(in_term))
  end

  test "rlp => app => rlp" do
    bin =
      :binary.encode_unsigned(
        0xF86708843B9ACA0082A2A0949E0A6D367859C47E7895557D5F763B954952FCB08084D09DE08A1CA0F40915BA7822D7CDA5C42B530E21616249E700082A4E7401E8C62775E7C5E219A01BE95441D88652AE5ED7E57ECF837EB1DDF844024E55E5EFB6CD2AA555C913DD
        # 0xF86708843B9ACA0082A2A0949E0A6D367859C47E7895557D5F763B954952FCB08084D09DE08A2CA0F40915BA7822D7CDA5C42B530E21616249E700082A4E7401E8C62775E7C5E219A01BE95441D88652AE5ED7E57ECF837EB1DDF844024E55E5EFB6CD2AA555C913DD
      )

    tx = Chain.Transaction.from_rlp(bin)
    bin2 = Rlp.encode!(Chain.Transaction.to_rlp(tx))
    assert bin == bin2
  end

  test "exact byte encodings at single-byte and length boundaries" do
    assert Rlp.encode!("") == <<0x80>>
    assert Rlp.encode!(<<0>>) == <<0x00>>
    assert Rlp.encode!(<<0x7F>>) == <<0x7F>>
    assert Rlp.encode!(<<0x80>>) == <<0x81, 0x80>>
    assert Rlp.encode!(<<0xFF>>) == <<0x81, 0xFF>>
    assert Rlp.encode!([]) == <<0xC0>>

    b55 = :binary.copy(<<0xAA>>, 55)
    b56 = :binary.copy(<<0xAA>>, 56)
    b255 = :binary.copy(<<0xBB>>, 255)
    b256 = :binary.copy(<<0xBB>>, 256)

    assert Rlp.encode!(b55) == <<0x80 + 55, b55::binary>>
    assert Rlp.encode!(b56) == <<0xB8, 56, b56::binary>>
    assert Rlp.encode!(b255) == <<0xB8, 255, b255::binary>>
    assert Rlp.encode!(b256) == <<0xB9, 1, 0, b256::binary>>

    l55 = List.duplicate(<<0x01>>, 55)
    l56 = List.duplicate(<<0x01>>, 56)
    l255 = List.duplicate(<<0x01>>, 255)
    l256 = List.duplicate(<<0x01>>, 256)

    assert Rlp.encode!(l55) == <<0xC0 + 55, :binary.copy(<<0x01>>, 55)::binary>>
    assert Rlp.encode!(l56) == <<0xF8, 56, :binary.copy(<<0x01>>, 56)::binary>>
    assert Rlp.encode!(l255) == <<0xF8, 255, :binary.copy(<<0x01>>, 255)::binary>>
    assert Rlp.encode!(l256) == <<0xF9, 1, 0, :binary.copy(<<0x01>>, 256)::binary>>
  end

  test "nested depth 50 and do_encode! fallback types" do
    nested = Enum.reduce(1..50, [<<"leaf">>], fn i, acc -> [<<i>>, acc] end)
    encoded_nested = Rlp.encode!(nested)
    assert Rlp.decode!(encoded_nested) == nested

    assert Rlp.encode!(1) == <<0x01>>
    assert Rlp.encode!(0x0400) == <<0x82, 0x04, 0x00>>
    assert Rlp.decode!(Rlp.encode!({<<0x01>>, 0x02})) == [<<0x01>>, <<0x02>>]
    assert Rlp.decode!(Rlp.encode!(%{a: <<0x01>>})) == [["a", <<0x01>>]]

    decoded_struct =
      Rlp.decode!(Rlp.encode!(%Chain.Account{nonce: 7, balance: 9, map_backed: nil}))

    assert ["nonce", <<7>>] in decoded_struct
    assert ["balance", <<9>>] in decoded_struct

    assert Rlp.decode!(Rlp.encode!(<<1::1, 0::1, 1::1>>)) == "101"
  end
end
