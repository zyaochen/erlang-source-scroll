#!/usr/bin/env bash
set -Eeuo pipefail
command -v erl >/dev/null 2>&1 || { echo "SKIP: erl not found"; exit 0; }
erl -noshell -eval '
  _ = [lists:seq(1, 500) || _ <- lists:seq(1, 200)],
  erlang:garbage_collect(),
  io:format("GC stats: ~p~n", [erlang:statistics(garbage_collection)]),
  io:format("GC info : ~p~n", [process_info(self(), garbage_collection_info)]),
  halt().
'
