# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SecurityEvmConsensusTest do
  use ExUnit.Case, async: false

  alias Chain.{Block, Transaction}

  test "Transaction.validate/1 rejects nil, short, and negative fields without crashing" do
    assert {2, nil} = Transaction.validate(%Transaction{chain_id: 5777, signature: nil})
    assert {2, 4} = Transaction.validate(%Transaction{chain_id: 5777, signature: <<1, 2, 3, 4>>})

    sig = :binary.copy(<<1>>, 65)

    assert {3, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, nonce: -1})

    assert {4, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, value: -1})

    assert {5, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, gasPrice: -1})

    assert {6, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, gasLimit: -1})

    assert true == Transaction.validate(%Transaction{chain_id: 5777, signature: sig})
  end

  test "Evm.eval_internal/1 returns evmc_out_of_gas instead of executing with negative gas" do
    tx = %Transaction{
      chain_id: 5777,
      nonce: 0,
      gasLimit: 1,
      gasPrice: 0,
      value: 0,
      to: <<1::160>>,
      data: ""
    }

    task = %Evm.Task{tx: tx, chain_state: Chain.State.new(), code: <<0x00>>}
    gas = Evm.Task.gas(task)
    assert gas < 0

    evm = %Evm{task: task, code: <<0x00>>, gas: gas}
    assert {:evmc_out_of_gas, %Evm{gas: 0, msg: :evmc_out_of_gas}} = Evm.eval_internal(evm)
  end

  test "ABI.decode_revert/1 and ABI.decode_types/2 handle out-of-bounds lengths safely" do
    bad_revert = <<8, 195, 121, 160, 32::256, 999_999::256, "hi">>
    assert {:evmc_revert, "blubb"} = ABI.decode_revert(bad_revert)

    bad_dynamic = <<999_999::256>>

    assert_raise ArgumentError, ~r/offset out of range/, fn ->
      ABI.decode_types(["string"], bad_dynamic)
    end

    bad_len = <<32::256, 999_999::256, 0::256>>

    assert_raise ArgumentError, ~r/length out of range/, fn ->
      ABI.decode_types(["bytes"], bad_len)
    end
  end

  test "Secp256k1.recover/3 rejects invalid signatures without crashing" do
    assert {:error, "invalid signature"} = Secp256k1.recover(<<>>, <<0::256>>, :none)
    assert {:error, "invalid signature"} = Secp256k1.recover(<<9, 0::512>>, <<0::256>>, :none)
    assert {:error, "invalid signature"} = Secp256k1.recover(<<0, 0::16>>, <<0::256>>, :none)
  end

  test "Block.miner_signature_valid?/1 rejects short garbage signatures" do
    bad = %Block{
      coinbase: nil,
      header: %Chain.Header{number: 100, miner_signature: <<1>>, block_hash: <<1::256>>}
    }

    refute Block.miner_signature_valid?(bad)

    good = %Block{
      coinbase: nil,
      header: %Chain.Header{number: 100, miner_signature: <<1::520>>, block_hash: <<1::256>>}
    }

    assert Block.miner_signature_valid?(good)
  end
end
