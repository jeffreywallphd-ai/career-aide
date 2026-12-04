#!/bin/bash
cd "$(dirname "$0")/.." && ./test/reset.sh 2>&1 | grep -v -E "wal_level|HINT|NOTICE" && su postgres -c "psql -d fl_test -f $PWD/test/scenario.sql" 2>&1 | grep -v -E "^(LINE|HINT|CONTEXT|PL/pgSQL|SQL statement| +\^)"
