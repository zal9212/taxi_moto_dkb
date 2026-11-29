import hashlib
from datetime import datetime, timedelta, timezone
from uuid import UUID, uuid4

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Request, Response, UploadFile, status
from fastapi.middleware.cors import CORSMiddleware
from jose import JWTError, jwt
from passlib.hash import argon2
from pydantic import BaseModel, Field, field_validator
from pydantic_settings import BaseSettings
from redis.asyncio import Redis
from sqlalchemy import select, text
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine

from .models import Account, Base, DeviceSession, Snapshot


class Settings(BaseSettings):
    database_url: str
    redis_url: str = "redis://redis:6379/0"
    jwt_secret: str
    jwt_algorithm: str = "HS256"
    access_token_expire_minutes: int = 43200
    cors_origins: str = "*"
    admin_phone: str
    admin_password: str

    model_config = {"env_file": ".env", "extra": "ignore"}

    @field_validator("jwt_secret")
    @classmethod
    def jwt_secret_is_long_enough(cls, value: str) -> str:
        if len(value) < 32 or value == "replace-with-a-long-random-secret":
            raise ValueError("JWT_SECRET must be at least 32 characters and unique")
        return value


settings = Settings()
engine = create_async_engine(settings.database_url, pool_pre_ping=True)
SessionFactory = async_sessionmaker(engine, expire_on_commit=False)
redis_client = Redis.from_url(settings.redis_url, decode_responses=True)

app = FastAPI(title="Douka Moto Sync API", version="1.0.0")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"] if settings.cors_origins == "*" else [x.strip() for x in settings.cors_origins.split(",")],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
    expose_headers=["X-Snapshot-Modified-At"],
)


async def get_db() -> AsyncSession:
    async with SessionFactory() as session:
        yield session


async def current_device_session(
    authorization: str | None = Header(default=None),
    db: AsyncSession = Depends(get_db),
) -> DeviceSession:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Missing bearer token")
    token = authorization.removeprefix("Bearer ").strip()
    try:
        payload = jwt.decode(token, settings.jwt_secret, algorithms=[settings.jwt_algorithm])
        account_id = int(payload["sub"])
        session_id = str(UUID(payload["sid"]))
    except (JWTError, KeyError, TypeError, ValueError):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid bearer token")

    device = await db.scalar(
        select(DeviceSession).where(
            DeviceSession.session_id == session_id,
            DeviceSession.account_id == account_id,
            DeviceSession.revoked.is_(False),
        )
    )
    if device is None:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Device access has been revoked")
    now = datetime.now(timezone.utc)
    last_seen = device.last_seen_at
    if last_seen.tzinfo is None:
        last_seen = last_seen.replace(tzinfo=timezone.utc)
    if now - last_seen >= timedelta(minutes=5):
        device.last_seen_at = now
        await db.commit()
    return device


class LoginRequest(BaseModel):
    phone_number: str
    pin: str = Field(min_length=4, max_length=4, pattern=r"^\d{4}$")
    device_key: str
    device_name: str = Field(min_length=1, max_length=100)


class PinChangeRequest(BaseModel):
    pin: str


class PhoneChangeRequest(BaseModel):
    phone_number: str
    pin: str = Field(min_length=4, max_length=4, pattern=r"^\d{4}$")


class TokenResponse(BaseModel):
    access_token: str
    token_type: str = "bearer"
    device_session_id: str


@app.on_event("startup")
async def startup() -> None:
    await redis_client.ping()
    async with engine.begin() as connection:
        await connection.run_sync(Base.metadata.create_all)
        await connection.execute(text(
            "ALTER TABLE accounts ADD COLUMN IF NOT EXISTS phone_number VARCHAR(32)"
        ))
        await connection.execute(text("""
            DO $$ BEGIN
              IF EXISTS (
                SELECT 1 FROM information_schema.columns
                WHERE table_name = 'accounts' AND column_name = 'email'
              ) THEN
                ALTER TABLE accounts ALTER COLUMN email DROP NOT NULL;
              END IF;
            END $$
        """))
        await connection.execute(text(
            "CREATE UNIQUE INDEX IF NOT EXISTS ix_accounts_phone_number ON accounts (phone_number)"
        ))
    if not settings.admin_phone.startswith("+") or not settings.admin_phone[1:].isdigit():
        raise RuntimeError("ADMIN_PHONE must use international format, for example +224600000000")
    if len(settings.admin_password) != 4 or not settings.admin_password.isdigit():
        raise RuntimeError("ADMIN_PASSWORD must be the 4-digit application PIN")
    async with SessionFactory() as db:
        phone = settings.admin_phone.strip()
        existing = await db.scalar(select(Account).order_by(Account.id).limit(1))
        if existing is None:
            existing = Account(
                phone_number=phone,
                password_hash=argon2.hash(settings.admin_password),
            )
            db.add(existing)
            await db.commit()
        elif existing.phone_number is None:
            existing.phone_number = phone
            existing.password_hash = argon2.hash(settings.admin_password)
            await db.commit()
    async with engine.begin() as connection:
        await connection.execute(text(
            "ALTER TABLE accounts ALTER COLUMN phone_number SET NOT NULL"
        ))


@app.on_event("shutdown")
async def shutdown() -> None:
    await redis_client.aclose()
    await engine.dispose()


@app.get("/health")
async def health() -> dict:
    return {"status": "ok"}


@app.get("/account")
async def get_account(
    device: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> dict:
    account = await db.get(Account, device.account_id)
    if account is None:
        raise HTTPException(status_code=401, detail="Account not found")
    return {"phone_number": account.phone_number}


@app.post("/auth/phone")
async def change_phone(
    request: PhoneChangeRequest,
    device: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> dict:
    phone = request.phone_number.strip()
    if (
        not phone.startswith("+")
        or not phone[1:].isdigit()
        or len(phone) < 9
        or len(phone) > 16
    ):
        raise HTTPException(
            status_code=400,
            detail="Enter a valid international phone number",
        )

    account = await db.get(Account, device.account_id)
    if account is None:
        raise HTTPException(status_code=401, detail="Account not found")
    if not argon2.verify(request.pin, account.password_hash):
        raise HTTPException(status_code=401, detail="Invalid PIN")

    existing = await db.scalar(select(Account).where(Account.phone_number == phone))
    if existing is not None and existing.id != account.id:
        raise HTTPException(status_code=409, detail="Phone number is already in use")

    account.phone_number = phone
    try:
        await db.commit()
    except IntegrityError:
        await db.rollback()
        raise HTTPException(status_code=409, detail="Phone number is already in use")
    return {"phone_number": phone}


@app.post("/sync/snapshot")
async def upload_snapshot(
    file: UploadFile = File(...),
    last_changed_at: str | None = Form(default=None),
    device: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> dict:
    database_bytes = await file.read(50 * 1024 * 1024 + 1)
    if len(database_bytes) > 50 * 1024 * 1024:
        raise HTTPException(status_code=413, detail="Snapshot exceeds 50 MB")
    if len(database_bytes) == 0:
        raise HTTPException(status_code=400, detail="Empty SQLite snapshot")
    if not database_bytes.startswith(b"SQLite format 3\x00"):
        raise HTTPException(status_code=400, detail="Invalid SQLite snapshot")

    if last_changed_at is None:
        modified_at = datetime.now(timezone.utc)
    else:
        try:
            modified_at = datetime.fromisoformat(last_changed_at.replace("Z", "+00:00"))
        except ValueError:
            raise HTTPException(status_code=400, detail="Invalid modification timestamp")
        if modified_at.tzinfo is None:
            raise HTTPException(status_code=400, detail="Modification timestamp must include a timezone")
        modified_at = modified_at.astimezone(timezone.utc)

    snapshot = await db.scalar(select(Snapshot).where(Snapshot.account_id == device.account_id))
    if snapshot is not None:
        current_modified_at = snapshot.modified_at
        if current_modified_at.tzinfo is None:
            current_modified_at = current_modified_at.replace(tzinfo=timezone.utc)
        if modified_at < current_modified_at:
            raise HTTPException(status_code=409, detail="A newer account snapshot already exists")
    if snapshot is None:
        snapshot = Snapshot(
            account_id=device.account_id,
            database_bytes=database_bytes,
            modified_at=modified_at,
        )
        db.add(snapshot)
    else:
        snapshot.database_bytes = database_bytes
        snapshot.modified_at = modified_at
    await db.commit()
    return {"modified_at": modified_at, "bytes": len(database_bytes)}


@app.head("/sync/snapshot")
async def snapshot_info(
    device: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> Response:
    snapshot = await db.scalar(select(Snapshot).where(Snapshot.account_id == device.account_id))
    if snapshot is None:
        raise HTTPException(status_code=404, detail="No server snapshot")
    return Response(
        status_code=200,
        headers={"X-Snapshot-Modified-At": snapshot.modified_at.isoformat()},
    )


@app.get("/sync/snapshot")
async def download_snapshot(
    device: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> Response:
    snapshot = await db.scalar(select(Snapshot).where(Snapshot.account_id == device.account_id))
    if snapshot is None:
        raise HTTPException(status_code=404, detail="No server snapshot")
    return Response(
        content=snapshot.database_bytes,
        media_type="application/vnd.sqlite3",
        headers={"X-Snapshot-Modified-At": snapshot.modified_at.isoformat()},
    )


def create_access_token(account_id: int, session_id: str) -> str:
    expire = datetime.now(timezone.utc) + timedelta(minutes=settings.access_token_expire_minutes)
    return jwt.encode(
        {"sub": str(account_id), "sid": session_id, "exp": expire},
        settings.jwt_secret,
        algorithm=settings.jwt_algorithm,
    )


@app.post("/auth/login", response_model=TokenResponse)
async def login(
    request: LoginRequest,
    http_request: Request,
    db: AsyncSession = Depends(get_db),
) -> TokenResponse:
    phone = request.phone_number.strip()
    if not phone.startswith("+") or not phone[1:].isdigit() or len(phone) < 9 or len(phone) > 16:
        raise HTTPException(status_code=400, detail="Enter a valid international phone number")
    client_ip = http_request.client.host if http_request.client else "unknown"
    rate_key = hashlib.sha256(f"{phone}:{client_ip}".encode()).hexdigest()
    attempts_key = f"login_attempts:{rate_key}"
    attempts = int(await redis_client.get(attempts_key) or 0)
    if attempts >= 5:
        raise HTTPException(status_code=429, detail="Too many attempts. Try again in 15 minutes.")

    account = await db.scalar(select(Account).where(Account.phone_number == phone))
    if account is None or not argon2.verify(request.pin, account.password_hash):
        attempts = await redis_client.incr(attempts_key)
        if attempts == 1:
            await redis_client.expire(attempts_key, 900)
        raise HTTPException(status_code=401, detail="Invalid phone number or PIN")
    await redis_client.delete(attempts_key)
    try:
        device_key = str(UUID(request.device_key))
    except ValueError:
        raise HTTPException(status_code=400, detail="Invalid device identifier")

    existing_sessions = await db.scalars(
        select(DeviceSession).where(
            DeviceSession.account_id == account.id,
            DeviceSession.device_key == device_key,
            DeviceSession.revoked.is_(False),
        )
    )
    for session in existing_sessions:
        session.revoked = True

    session_id = str(uuid4())
    device = DeviceSession(
        session_id=session_id,
        account_id=account.id,
        device_key=device_key,
        device_name=request.device_name.strip(),
        created_at=datetime.now(timezone.utc),
        last_seen_at=datetime.now(timezone.utc),
    )
    db.add(device)
    await db.commit()
    return TokenResponse(
        access_token=create_access_token(account.id, session_id),
        device_session_id=session_id,
    )


@app.get("/devices")
async def list_devices(
    current: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> dict:
    devices = (
        await db.scalars(
            select(DeviceSession)
            .where(
                DeviceSession.account_id == current.account_id,
                DeviceSession.revoked.is_(False),
            )
            .order_by(DeviceSession.last_seen_at.desc())
        )
    ).all()
    return {"devices": [
        {
            "session_id": device.session_id,
            "device_name": device.device_name,
            "created_at": device.created_at.isoformat(),
            "last_seen_at": device.last_seen_at.isoformat(),
            "is_current": device.session_id == current.session_id,
        }
        for device in devices
    ]}


@app.post("/devices/{session_id}/revoke")
async def revoke_device(
    session_id: str,
    current: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> dict:
    device = await db.scalar(
        select(DeviceSession).where(
            DeviceSession.session_id == session_id,
            DeviceSession.account_id == current.account_id,
            DeviceSession.revoked.is_(False),
        )
    )
    if device is None:
        raise HTTPException(status_code=404, detail="Active device not found")
    device.revoked = True
    await db.commit()
    return {"revoked": True, "session_id": session_id}


@app.post("/auth/pin")
async def change_pin(
    request: PinChangeRequest,
    device: DeviceSession = Depends(current_device_session),
    db: AsyncSession = Depends(get_db),
) -> dict:
    if len(request.pin) != 4 or not request.pin.isdigit():
        raise HTTPException(status_code=400, detail="Le PIN doit contenir 4 chiffres")
    account = await db.get(Account, device.account_id)
    if account is None:
        raise HTTPException(status_code=401, detail="Account not found")
    account.password_hash = argon2.hash(request.pin)
    await db.commit()
    return {"status": "updated"}

