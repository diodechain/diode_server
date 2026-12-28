# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule TransactionTest do
  use ExUnit.Case
  alias Chain.Transaction
  alias Chain.State
  alias Chain.Account

  test "recoding" do
    [from, to] = Diode.wallets() |> Enum.reverse() |> Enum.take(2)

    before = Chain.with_peak_state(fn state -> state end)
    nonce = State.ensure_account(before, from) |> Account.nonce()
    to = Wallet.address!(to)

    tx =
      Network.Rpc.create_transaction(from, <<"">>, %{
        "value" => 1000,
        "nonce" => nonce,
        "to" => to,
        "gasPrice" => 0
      })

    rlp = tx |> Transaction.to_rlp() |> Rlp.encode!()
    tx2 = Transaction.from_rlp(rlp)

    assert tx == tx2
    assert tx2.chain_id == Diode.chain_id()
  end

  test "contract address" do
    key =
      "0x69ce0ceadb0cb471e1d75c93591ab95062d7381b5f8196dcd0dd576b31ee7c40"
      |> Base16.decode()

    target =
      "0x23A126345Fce78f9A5aD2960ca62aB2080f902B0"
      |> Base16.decode()

    from = Wallet.from_privkey(key)

    tx =
      Network.Rpc.create_transaction(from, <<"0xff">>, %{
        "nonce" => 0
      })

    assert Transaction.contract_creation?(tx) == true
    assert Transaction.new_contract_address(tx) == target
  end

  test "decoding metamask signed transaction" do
    origin = "0x2e13a61e2be33404976f7e04dd7e99f9ec1f0edf"

    tx =
      "0xf90386018085174876e8008080b90333608060405234801561001057600080fd5b506040516060806102d383398101604090815281516020830151919092015160018054600160a060020a03938416600160a060020a03199182161790915560008054948416948216949094179093556002805492909116919092161790556102568061007d6000396000f3006080604052600436106100775763ffffffff7c01000000000000000000000000000000000000000000000000000000006000350416633c5f7d46811461007c5780634ef1aee4146100a45780634fb3ccc5146100df578063504f04b714610110578063570ca7351461013c578063d90bd65114610151575b600080fd5b34801561008857600080fd5b506100a2600160a060020a03600435166024351515610172565b005b3480156100b057600080fd5b506100cb600160a060020a036004358116906024351661019d565b604080519115158252519081900360200190f35b3480156100eb57600080fd5b506100f46101bd565b60408051600160a060020a039092168252519081900360200190f35b34801561011c57600080fd5b506100a2600160a060020a036004358116906024351660443515156101cc565b34801561014857600080fd5b506100f4610206565b34801561015d57600080fd5b506100cb600160a060020a0360043516610215565b600160a060020a03919091166000908152600660205260409020805460ff1916911515919091179055565b600760209081526000928352604080842090915290825290205460ff1681565b600254600160a060020a031681565b600160a060020a03928316600090815260076020908152604080832094909516825292909252919020805460ff1916911515919091179055565b600154600160a060020a031681565b60066020526000908152604090205460ff16815600a165627a7a723058208df217001cef7e510f8f0352585a03e46b30eba1feaeaf76becbe261832a627f002900000000000000000000000050000000000000000000000000000000000000000000000000000000000000002e13a61e2be33404976f7e04dd7e99f9ec1f0edf0000000000000000000000002e13a61e2be33404976f7e04dd7e99f9ec1f0edf830140caa027cf2c32c9aebf122668b020501f16b0ce9dda8bac8e17c46569c8ad93409c35a0559df7c2b3e34c26b04325aeeac8560bfb24179df1366c250a662ab1fbf094a9"
      |> Base16.decode()

    tx = Transaction.from_rlp(tx)
    assert Transaction.chain_id(tx) == 41043
    assert Wallet.address!(Transaction.origin(tx)) == Base16.decode(origin)
  end

  test "transaction hash uses sha256 across diode and legacy chain ids" do
    [from, to] = Diode.wallets() |> Enum.reverse() |> Enum.take(2)
    to_addr = Wallet.address!(to)

    # Current chain_id
    tx =
      Network.Rpc.create_transaction(from, <<"">>, %{
        "value" => 1000,
        "nonce" => 0,
        "to" => to_addr,
        "gasPrice" => 0
      })

    rlp = tx |> Transaction.to_rlp() |> Rlp.encode!()
    assert Transaction.hash(tx) == Hash.sha2_256(rlp)

    # Legacy pre-EIP-155 (chain_id: nil)
    legacy_tx =
      Network.Rpc.create_transaction(from, <<"">>, %{
        "value" => 1000,
        "nonce" => 0,
        "to" => to_addr,
        "gasPrice" => 0,
        "chainId" => nil
      })

    legacy_rlp = legacy_tx |> Transaction.to_rlp() |> Rlp.encode!()
    assert Transaction.hash(legacy_tx) == Hash.sha2_256(legacy_rlp)

    # Historical deprecated Diode chain_id (41043)
    raw_hex =
      "0xf90386018085174876e8008080b90333608060405234801561001057600080fd5b506040516060806102d383398101604090815281516020830151919092015160018054600160a060020a03938416600160a060020a03199182161790915560008054948416948216949094179093556002805492909116919092161790556102568061007d6000396000f3006080604052600436106100775763ffffffff7c01000000000000000000000000000000000000000000000000000000006000350416633c5f7d46811461007c5780634ef1aee4146100a45780634fb3ccc5146100df578063504f04b714610110578063570ca7351461013c578063d90bd65114610151575b600080fd5b34801561008857600080fd5b506100a2600160a060020a03600435166024351515610172565b005b3480156100b057600080fd5b506100cb600160a060020a036004358116906024351661019d565b604080519115158252519081900360200190f35b3480156100eb57600080fd5b506100f46101bd565b60408051600160a060020a039092168252519081900360200190f35b34801561011c57600080fd5b506100a2600160a060020a036004358116906024351660443515156101cc565b34801561014857600080fd5b506100f4610206565b34801561015d57600080fd5b506100cb600160a060020a0360043516610215565b600160a060020a03919091166000908152600660205260409020805460ff1916911515919091179055565b600760209081526000928352604080842090915290825290205460ff1681565b600254600160a060020a031681565b600160a060020a03928316600090815260076020908152604080832094909516825292909252919020805460ff1916911515919091179055565b600154600160a060020a031681565b60066020526000908152604090205460ff16815600a165627a7a723058208df217001cef7e510f8f0352585a03e46b30eba1feaeaf76becbe261832a627f002900000000000000000000000050000000000000000000000000000000000000000000000000000000000000002e13a61e2be33404976f7e04dd7e99f9ec1f0edf0000000000000000000000002e13a61e2be33404976f7e04dd7e99f9ec1f0edf830140caa027cf2c32c9aebf122668b020501f16b0ce9dda8bac8e17c46569c8ad93409c35a0559df7c2b3e34c26b04325aeeac8560bfb24179df1366c250a662ab1fbf094a9"

    raw_rlp = Base16.decode(raw_hex)
    old_tx = Transaction.from_rlp(raw_rlp)
    assert Transaction.chain_id(old_tx) == 41043
    assert Transaction.hash(old_tx) == Hash.sha2_256(raw_rlp)

    # Fake signature hashes to_message/1 with SHA2-256
    fake_tx =
      Network.Rpc.create_transaction(
        from,
        <<"">>,
        %{
          "value" => 1000,
          "nonce" => 0,
          "to" => to_addr,
          "gasPrice" => 0
        },
        false
      )

    assert Transaction.hash(fake_tx) == fake_tx |> Transaction.to_message() |> Hash.sha2_256()
  end

  test "valid_chain_id? allows only current chain_id and nil" do
    base = %Transaction{chain_id: Diode.chain_id()}
    assert Transaction.valid_chain_id?(base)
    assert Transaction.valid_chain_id?(%{base | chain_id: nil})

    for foreign_id <- [0, 1, 137, 1284] do
      refute Transaction.valid_chain_id?(%{base | chain_id: foreign_id})
    end
  end

  test "eth_sendRawTransaction rejects foreign chain_id" do
    wallet = Wallet.new()
    [to] = Diode.wallets() |> Enum.take(1)

    foreign_tx =
      Network.Rpc.create_transaction(wallet, <<"">>, %{
        "value" => 0,
        "nonce" => 0,
        "to" => Wallet.address!(to),
        "gasPrice" => 0,
        "chainId" => 1
      })

    hex = foreign_tx |> Transaction.to_rlp() |> Rlp.encode!() |> Base16.encode()
    foreign_hash = Transaction.hash(foreign_tx)

    assert {400, %{"code" => -33000, "message" => msg}} =
             Network.Rpc.handle_jsonrpc(%{
               "method" => "eth_sendRawTransaction",
               "params" => [hex],
               "id" => 1
             })

    assert msg =~ "invalid chain_id 1"
    refute Enum.any?(Chain.Pool.transactions(), fn tx -> Transaction.hash(tx) == foreign_hash end)
  end
end
