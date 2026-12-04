#!/bin/bash
# Rebuild a throwaway local database and apply the stub + migrations.
set -e
cd "$(dirname "$0")/.."
su postgres -c "dropdb --if-exists fl_test && createdb fl_test"
for f in test/supabase_stub.sql supabase/migrations/001_schema.sql supabase/migrations/002_functions.sql supabase/migrations/003_seed.sql; do
  su postgres -c "psql -q -v ON_ERROR_STOP=1 -d fl_test -f $PWD/$f" > /dev/null || { echo "FAILED in $f"; exit 1; }
done
echo "migrations OK"
