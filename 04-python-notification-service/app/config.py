"""notification-service's settings, read once from environment variables (or a local .env file) and validated.

Same library as python-validator (pydantic-settings). Each setting is one environment variable of the same name.
The database address is given in parts, never as one URL: a written-out connection URL is what secret scanners report
as a possible credential (Stage 4, lesson A12), and the parts are all that differs between Compose and this machine.
"""

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    # --- Its own database (Stage 5, lesson A7): host, port, name and user differ between Compose and a local run.
    NOTIFICATION_DB_HOST: str = "127.0.0.1"
    NOTIFICATION_DB_PORT: int = 5432
    NOTIFICATION_DB_NAME: str = "notification"
    NOTIFICATION_DB_USER: str = "notification_app"
    # Required, with no default: the service refuses to start without it (python-validator's API token works the same).
    NOTIFICATION_DB_PASSWORD: str = Field(default=...)

    # --- Kafka. In Compose kafka:19092 (the INTERNAL door); on this machine the HOST door.
    KAFKA_BOOTSTRAP_SERVERS: str = "127.0.0.1:9092"
    # The consumer group: notification-service's own bookmark in each partition, independent of usage-service's.
    NOTIFICATION_GROUP_ID: str = "notification-service"

    # --- Failure handling (lesson A4). An event that fails for a reason that may pass (the database restarting) is
    # tried this many times in all, with this pause between tries; then it goes to the dead-letter topic.
    NOTIFICATION_MAX_ATTEMPTS: int = Field(default=3, ge=1)
    NOTIFICATION_RETRY_PAUSE_SECONDS: float = Field(default=1.0, ge=0)

    # --- Who is told about a usage alert. Grid alerts go to the zone's contact in the table zone_contact instead.
    NOTIFICATION_USAGE_RECIPIENT: str = "customer-care@utility.example"

    # --- false: the web endpoint runs without the consumer (the endpoint tests use it).
    NOTIFICATION_CONSUMER_ENABLED: bool = True

    model_config = SettingsConfigDict(env_file=".env", env_file_encoding="utf-8", extra="ignore")


def load() -> Settings:
    """A fresh Settings object. A function, not a module-level object, so a test can change the environment first."""
    return Settings()
