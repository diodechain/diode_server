# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Random do
  @moduledoc """
  Random provides random number helpers.
  """

  def uint63h(), do: random(4_294_967_295, 9_223_372_036_854_775_807)

  @spec random(integer(), integer()) :: integer()
  def random(lo, hi) do
    :rand.uniform(hi - lo) + lo
  end
end
