#!/usr/bin/env bash
set -Eeuo pipefail
command -v erl >/dev/null 2>&1 || { echo "SKIP: erl not found"; exit 0; }
erl -noshell -eval '
  {reductions, R0} = process_info(self(), reductions),
  _ = lists:sum(lists:seq(1, 2000)),
  {reductions, R1} = process_info(self(), reductions),
  io:format("OTP ~s: reductions delta = ~p (context_reductions ~p)~n",
            [erlang:system_info(otp_release), R1 - R0, 4000]),
  halt().
'
