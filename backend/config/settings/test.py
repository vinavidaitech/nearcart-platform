"""Settings used by pytest. Needs a PostgreSQL database (see DATABASE_URL)."""
import os
import tempfile

os.environ.setdefault("DJANGO_SECRET_KEY", "test-only-secret-key")
os.environ.setdefault("ALLOWED_HOSTS", "*")
os.environ.setdefault("REDIS_URL", "redis://localhost:6379/0")
os.environ.setdefault(
    "DATABASE_URL", "postgres://vinavidai:yourpassword@localhost:5432/vinavidai"
)

from .base import *  # noqa: E402,F401,F403

DEBUG = False
REFRESH_COOKIE_SECURE = False

# No Redis needed in tests.
CACHES = {"default": {"BACKEND": "django.core.cache.backends.locmem.LocMemCache"}}
EMAIL_BACKEND = "django.core.mail.backends.locmem.EmailBackend"
PASSWORD_HASHERS = ["django.contrib.auth.hashers.MD5PasswordHasher"]
MEDIA_ROOT = tempfile.mkdtemp(prefix="nearcart-test-media-")
