#!/usr/bin/env bash
set -Eeuo pipefail
command -v erl >/dev/null 2>&1 || { echo "SKIP: erl not found"; exit 0; }
erl -noshell -eval '
  io:format("OTP ~s (wordsize=~p B)~n", [erlang:system_info(otp_release), erlang:system_info(wordsize)]),
  T = {a, b, c},
  Shared = {T, T},
  io:format("small int size = ~p words~n", [erts_debug:size(42)]),
  io:format("3-tuple size   = ~p words~n", [erts_debug:size(T)]),
  io:format("shared {T,T}   = size ~p vs flat_size ~p words~n", [erts_debug:size(Shared), erts_debug:flat_size(Shared)]),
  halt().
'
