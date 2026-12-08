"""How Alembic connects for notification-service. Called by every alembic command (the job notification-db-migrate).

The address is built from the service's own settings (app/config.py), part by part, so no file holds a connection
URL. SQLAlchemy is only the connection layer Alembic needs; the migrations themselves are plain SQL.
"""

from alembic import context
from sqlalchemy import URL, create_engine, pool

from app.config import load

if context.is_offline_mode():
    raise RuntimeError("Offline mode (writing SQL to a file) is not used in this project.")

s = load()
url = URL.create("postgresql+psycopg", username=s.NOTIFICATION_DB_USER, password=s.NOTIFICATION_DB_PASSWORD,
                 host=s.NOTIFICATION_DB_HOST, port=s.NOTIFICATION_DB_PORT, database=s.NOTIFICATION_DB_NAME)
# NullPool: one connection for the run, then closed. A migration is a short job.
engine = create_engine(url, poolclass=pool.NullPool)
with engine.connect() as connection:
    context.configure(connection=connection, target_metadata=None)
    with context.begin_transaction():          # one transaction per run: a failed migration leaves nothing half-done
        context.run_migrations()
engine.dispose()
