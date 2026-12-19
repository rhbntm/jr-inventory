#!/bin/sh

echo "Waiting for database to be ready..."
sleep 5

echo "Running database migrations..."
# Never start the app on a database that is missing migrations. Exiting lets Docker's
# restart policy try again (e.g. once the database is reachable).
if ! npx prisma migrate deploy; then
  echo "Database migrations failed; not starting the app." >&2
  exit 1
fi

echo "Starting the application..."
exec node server.js
