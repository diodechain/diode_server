# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SecuritySafeAtomsColdBootTest do
  use ExUnit.Case, async: true

  # Regression: `[:safe]` decoding rejected legitimate persisted terms (`%Chain.Header{}`,
  # `%Chain.State{}`, ...) on a cold VM because the modules defining those atoms had not been
  # loaded yet (interactive mode loads lazily). A fresh VM must be able to decode them,
  # while attacker-created atoms must still be rejected.

  @script """
  bin = Base.decode64!(System.fetch_env!("TERM_B64"))

  result =
    try do
      t = BertInt.decode!(bin)
      "OK " <> inspect(t.__struct__)
    rescue
      e -> "FAIL " <> inspect(e)
    end

  IO.puts("RESULT: " <> result)
  """

  defp decode_in_fresh_vm(term_bin) do
    paths = :code.get_path() |> Enum.flat_map(&["-pa", to_string(&1)])
    script = Path.join(System.tmp_dir!(), "cold_boot_#{System.unique_integer([:positive])}.exs")
    File.write!(script, @script)

    try do
      {out, 0} =
        System.cmd("elixir", paths ++ [script],
          env: [{"TERM_B64", Base.encode64(term_bin)}],
          stderr_to_stdout: true
        )

      out |> String.split("\n") |> Enum.find(&String.starts_with?(&1, "RESULT: "))
    after
      File.rm(script)
    end
  end

  @tag timeout: 120_000
  test "cold VM decodes persisted Chain.Header / Chain.Block / compact Chain.State" do
    header = %Chain.Header{number: 5}
    block = %Chain.Block{coinbase: nil, header: header, transactions: []}
    addr = <<1::160>>

    state =
      Chain.State.new()
      |> Chain.State.set_account(addr, Chain.Account.new(nonce: 1, balance: 5, code: <<1, 2>>))
      |> Chain.State.storage_put_map(%{addr => %{<<1::256>> => <<2::256>>}})
      |> Chain.State.compact()

    # NIF-created `Elixir.MapMerkleTree` tag must be present in the persisted term
    assert BertInt.encode!(state) |> :zlib.unzip() |> :binary.match("MapMerkleTree") != :nomatch

    for {term, name} <- [
          {header, "Chain.Header"},
          {block, "Chain.Block"},
          {state, "Chain.State"}
        ] do
      for encoded <- [BertInt.encode!(term), BertInt.encode_zstd!(term)] do
        assert decode_in_fresh_vm(encoded) == "RESULT: OK #{name}",
               "cold decode of #{name} failed"
      end
    end
  end

  @tag timeout: 120_000
  test "cold VM still rejects attacker-created atoms" do
    fresh = "sec_cold_never_existed_#{System.unique_integer([:positive])}"
    etf = <<131, 100, byte_size(fresh)::16, fresh::binary>>
    paths = :code.get_path() |> Enum.flat_map(&["-pa", to_string(&1)])

    script =
      Path.join(System.tmp_dir!(), "cold_boot_atom_#{System.unique_integer([:positive])}.exs")

    File.write!(script, """
    bin = Base.decode64!(System.fetch_env!("TERM_B64"))

    result =
      try do
        BertInt.decode!(bin)
        "ACCEPTED"
      rescue
        ArgumentError -> "REJECTED"
      end

    IO.puts("RESULT: " <> result)
    """)

    try do
      {out, 0} =
        System.cmd("elixir", paths ++ [script],
          env: [{"TERM_B64", Base.encode64(etf)}],
          stderr_to_stdout: true
        )

      assert out =~ "RESULT: REJECTED"
    after
      File.rm(script)
    end
  end
end
