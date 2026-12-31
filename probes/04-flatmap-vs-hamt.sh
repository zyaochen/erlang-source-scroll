#!/usr/bin/env bash
set -Eeuo pipefail
command -v erl >/dev/null 2>&1 || { echo "SKIP: erl not found"; exit 0; }
erl -noshell -eval '
  M32 = maps:from_list([{I, I} || I <- lists:seq(1, 32)]),
  M33 = maps:from_list([{I, I} || I <- lists:seq(1, 33)]),
  io:format("32 keys: size=~p words, sorted?=~p~n", [erts_debug:size(M32), maps:keys(M32) =:= lists:seq(1, 32)]),
  io:format("33 keys: size=~p words, sorted?=~p~n", [erts_debug:size(M33), maps:keys(M33) =:= lists:seq(1, 33)]),
  halt().
'
