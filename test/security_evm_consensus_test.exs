# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SecurityEvmConsensusTest do
  use ExUnit.Case, async: false

  alias Chain.{Block, Transaction}

  test "Transaction.validate/1 rejects nil, short, malformed, unrecoverable, and negative fields" do
    assert {2, nil} = Transaction.validate(%Transaction{chain_id: 5777, signature: nil})

    assert {2, <<1, 2, 3, 4>>} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: <<1, 2, 3, 4>>})

    assert {2, <<9, 0::512>>} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: <<9, 0::512>>})

    wallet = Wallet.new()

    valid_tx =
      %Transaction{
        chain_id: 5777,
        nonce: 1,
        gasLimit: 21_000,
        gasPrice: 0,
        value: 0,
        to: <<1::160>>,
        data: <<>>
      }
      |> Transaction.sign(Wallet.privkey!(wallet))

    sig = valid_tx.signature

    assert {3, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, nonce: -1})

    assert {4, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, value: -1})

    assert {5, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, gasPrice: -1})

    assert {6, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, gasLimit: -1})

    assert {7, false} =
             Transaction.validate(%Transaction{
               chain_id: 5777,
               signature: sig,
               to: <<1::160>>,
               data: 123
             })

    assert {7, false} =
             Transaction.validate(%Transaction{
               chain_id: 5777,
               signature: sig,
               to: nil,
               init: :bad
             })

    assert {8, false} =
             Transaction.validate(%Transaction{chain_id: 5777, signature: sig, to: <<1, 2, 3>>})

    assert {9, false} =
             Transaction.validate(%Transaction{chain_id: :bad, signature: sig, to: <<1::160>>})

    assert {10, {:error, ~c"ecdsa recovery problem"}} =
             Transaction.validate(%Transaction{
               chain_id: 5777,
               signature: <<0::520>>,
               to: <<1::160>>
             })

    assert {10, {:error, ~c"ecdsa recovery problem"}} =
             Transaction.validate(%Transaction{
               chain_id: 5777,
               signature: <<1::520>>,
               to: <<1::160>>
             })

    assert true == Transaction.validate(valid_tx)
  end

  test "Evm.eval_internal/1 returns evmc_out_of_gas with empty out binary on negative gas" do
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

    assert {:evmc_out_of_gas, %Evm{gas: 0, out: "", msg: :evmc_out_of_gas}} =
             Evm.eval_internal(evm)
  end

  test "Evm CREATE and CREATE2 subcalls with forwarded gas < 21_000 do not crash on nil out" do
    wallet = Wallet.new()
    from = Wallet.address!(wallet)
    contract_addr = <<0x42::160>>
    block = %Block{header: %Chain.Header{number: 100}, coinbase: wallet}

    # CREATE(value=0, offset=0, size=1) then STOP; with outer gasLimit=60_000, remaining after 32k CREATE is ~7k (< 21k)
    create_code = <<0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xF0, 0x00>>
    # CREATE2(value=0, offset=0, size=1, salt=0) then STOP
    create2_code = <<0x60, 0x00, 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xF5, 0x00>>

    for code <- [create_code, create2_code] do
      state =
        Chain.State.new()
        |> Chain.State.set_account(from, Chain.Account.new(nonce: 1, balance: 1_000_000))
        |> Chain.State.set_account(contract_addr, Chain.Account.new(nonce: 1, code: code))

      tx =
        %Transaction{
          chain_id: 5777,
          nonce: 1,
          gasLimit: 60_000,
          gasPrice: 0,
          value: 0,
          to: contract_addr,
          data: <<>>
        }
        |> Transaction.sign(Wallet.privkey!(wallet))

      assert {:ok, _new_state, %Chain.TransactionReceipt{}} = Transaction.apply(tx, block, state)
    end
  end

  test "Evm IPC handlers guard copy_code (cc) and emit_log (lo) edge cases" do
    wallet = Wallet.new()
    from = Wallet.address!(wallet)
    contract_addr = <<0x55::160>>
    block = %Block{header: %Chain.Header{number: 100}, coinbase: wallet}

    # EXTCODECOPY with offset > code_size and size == 0, then LOG0 (count == 0), then STOP
    code =
      <<0x60, 0x20, 0x60, 0xFF, 0x60, 0x00, 0x60, 0x55, 0x3C>> <>
        <<0x60, 0x00, 0x60, 0xFF, 0x60, 0x00, 0x60, 0x55, 0x3C>> <>
        <<0x60, 0x00, 0x60, 0x00, 0xA0, 0x00>>

    state =
      Chain.State.new()
      |> Chain.State.set_account(from, Chain.Account.new(nonce: 1, balance: 1_000_000))
      |> Chain.State.set_account(contract_addr, Chain.Account.new(nonce: 1, code: code))

    tx =
      %Transaction{
        chain_id: 5777,
        nonce: 1,
        gasLimit: 100_000,
        gasPrice: 0,
        value: 0,
        to: contract_addr,
        data: <<>>
      }
      |> Transaction.sign(Wallet.privkey!(wallet))

    assert {:ok, _s, %Chain.TransactionReceipt{msg: :ok, logs: [{^contract_addr, [], <<>>}]}} =
             Transaction.apply(tx, block, state)

    # Direct emit_log OOB count test
    evm = %Evm{task: %Evm.Task{chain_state: Chain.State.new(), tx: tx}, logs: []}

    bad_log =
      <<"lo", contract_addr::binary-size(20), 0::unsigned-little-size(64),
        2::unsigned-little-size(64), 0::256>>

    assert_raise ArgumentError, ~r/invalid emit_log topic count/, fn ->
      Evm.__process_data__(bad_log, evm)
    end
  end

  test "ABI.decode_revert/1 and ABI.decode_types/2 handle out-of-bounds lengths and round-trips" do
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

    # Round-trips for empty, short, exact-32, and >32 dynamic values
    assert [""] = ABI.decode_types(["string"], ABI.encode_args(["string"], [""]))
    assert ["hi"] = ABI.decode_types(["string"], ABI.encode_args(["string"], ["hi"]))

    exact_32 = :binary.copy(<<0xAA>>, 32)
    assert [^exact_32] = ABI.decode_types(["bytes"], ABI.encode_args(["bytes"], [exact_32]))

    over_32 = :binary.copy(<<0xBB>>, 33)
    assert [^over_32] = ABI.decode_types(["bytes"], ABI.encode_args(["bytes"], [over_32]))
  end

  test "Secp256k1.recover/3 rejects invalid signatures and recovers valid ones" do
    assert {:error, "invalid signature"} = Secp256k1.recover(<<>>, <<0::256>>, :none)
    assert {:error, "invalid signature"} = Secp256k1.recover(<<9, 0::512>>, <<0::256>>, :none)
    assert {:error, "invalid signature"} = Secp256k1.recover(<<0, 0::16>>, <<0::256>>, :none)

    wallet = Wallet.new()
    msg = Hash.keccak_256("diode-sec-test")
    sig = Secp256k1.sign(Wallet.privkey!(wallet), msg, :none)
    assert <<recid, _::binary-size(64)>> = sig
    assert recid in 0..3
    assert {:ok, pubkey} = Secp256k1.recover(sig, msg, :none)
    assert pubkey == Wallet.pubkey!(wallet)
  end

  test "Block.miner_signature_valid?/1 enforces recoverable compact signatures and reject reason handles non-binary" do
    for sig <- [
          nil,
          <<>>,
          <<1>>,
          <<0::520>>,
          <<1::520>>,
          <<9, 0::512>>,
          <<4, 1::512>>,
          <<0, :binary.copy(<<0xFF>>, 64)::binary>>,
          123,
          :bad
        ] do
      blk = %Block{
        coinbase: nil,
        header: %Chain.Header{number: 100, miner_signature: sig, block_hash: <<1::256>>}
      }

      refute Block.miner_signature_valid?(blk)
      assert is_binary(Block.sync_wire_reject_reason(blk))
    end

    wallet = Wallet.new()
    signed_header = Chain.Header.sign(%Chain.Header{number: 100, block_hash: <<1::256>>}, wallet)

    signed_block = %Block{coinbase: nil, header: signed_header}
    assert Block.miner_signature_valid?(signed_block)
  end
end
