#!/usr/bin/env bash
set -Eeuo pipefail
command -v erl >/dev/null 2>&1 || { echo "SKIP: erl not found"; exit 0; }
erl -noshell -eval '
  Big = binary:copy(<<$a>>, 1024 * 64),
  Sub = binary:part(Big, 0, 8),
  Copy = binary:copy(Sub),
  io:format("Sub  byte_size=~p, referenced_byte_size=~p~n", [byte_size(Sub), binary:referenced_byte_size(Sub)]),
  io:format("Copy byte_size=~p, referenced_byte_size=~p~n", [byte_size(Copy), binary:referenced_byte_size(Copy)]),
  halt().
'
