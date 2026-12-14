"""Configuration management for Bonito."""

from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    """Application settings loaded from environment variables."""

    # UDP Configuration
    udp_port: int = 20777
    udp_buffer_size: int = 2048

    # Dashboard Configuration
    dashboard_host: str = "127.0.0.1"
    dashboard_port: int = 8000
    debug: bool = False

    # Logging
    log_level: str = "INFO"

    class Config:
        env_file = ".env"
        case_sensitive = False


settings = Settings()
