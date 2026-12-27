"""Resume a selected phone invitation. Private output never uses the JSON pipe."""

import hashlib
import html
import os
import re
import secrets
import sqlite3
import stat
import subprocess  # nosec B404
import sys
from dataclasses import dataclass, replace
from datetime import datetime
from pathlib import Path
from typing import Final
from uuid import UUID

from pydantic import TypeAdapter

from health_bridge.cli_helper_setup import supported
from health_bridge.cli_installation import (
    FileIdentity,
    Installation,
    PairingPage,
    State,
    config_directory,
    inspect_installation,
    present,
)
from health_bridge.cli_invocation import installed_command
from health_bridge.cli_lifecycle import ERRORS
from health_bridge.cli_native_progress import identity_scope
from health_bridge.cli_native_setup import native_ready
from health_bridge.cli_setup_lock import (
    SetupTransaction,
    checkpoint_phase,
    setup_transaction,
)
from health_bridge.cli_setup_progress import progress
from health_bridge.cli_setup_runtime import route_verified
from health_bridge.cli_tailscale import fingerprint
from health_bridge.cli_ui_protocol import (
    Finish,
    PairingObservation,
    PairingRequest,
    Presentation,
    Renewal,
)
from health_bridge.mailbox.helper_lifecycle import HelperError
from health_bridge.private_files import PRIVATE_FILE_MODE
from health_bridge.receiver.invitations import (
    DirectReservation,
    IssuedPairingInvitation,
    NativeReservation,
    create_pairing_invitation,
    matches_direct_invitation,
    matches_native_invitation,
    prepare_direct_invitation,
    prepare_native_invitation,
)
from health_bridge.receiver.mailbox_keys import MailboxKeyStore, MailboxKeyStoreError
from health_bridge.receiver.pairing import (
    ReceiverPairingInvitationBundle,
    invitation_bundle,
    pairing_deep_link,
    pairing_invitation_from_deep_link,
)
from health_bridge.receiver.pairing_setup_page import (
    render_pairing_setup_page,
    terminal_qr,
)
from health_bridge.receiver.transports import ReceiverTransport
from health_bridge.storage._database_lock_files import require_path_identity
from health_bridge.storage._query_database import (
    DatabaseReadError,
    connect_query_database,
)
from health_bridge.storage.database import connect_database

_LIMIT: Final = 2_097_152
_TTY: Final = 3


@dataclass(frozen=True, slots=True)
class PairingView:
    state: str
    snapshot: str = ""
    expires: str = ""
    desktop: bool = False
    columns: int = 0
    rows: int = 0
    command: str = ""
    native: bool = False
    connect: str = ""


def desktop_session() -> bool:
    if any(
        os.environ.get(key)
        for key in ("SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT", "STY", "TMUX", "ZELLIJ")
    ) or os.getenv("TERM", "").startswith(("screen", "tmux")):
        return False
    if sys.platform == "darwin":
        return True
    return sys.platform == "linux" and bool(
        os.getenv("WAYLAND_DISPLAY")
        or re.fullmatch(r":\d+(?:\.\d+)?", os.getenv("DISPLAY", ""))
    )


def trusted_terminal() -> bool:
    # The isolated backend has pipes for stdin/stdout. Node also inherits the
    # original terminal descriptors so disclosure never passes through Node.
    try:
        return all(
            os.isatty(fd)
            and os.ttyname(fd) == os.ttyname(_TTY)
            and os.tcgetpgrp(fd) == os.getpgrp()
            for fd in (3, 4, 5)
        )
    except OSError:
        return False


def _location(invitation: str) -> Path:
    return config_directory() / f"pairing-{invitation}.html"


def _bundle(issued: IssuedPairingInvitation) -> ReceiverPairingInvitationBundle:
    identity = (
        MailboxKeyStore.production().observe_identity()
        if issued.transport == ReceiverTransport.MAILBOX
        else None
    )
    return invitation_bundle(issued, identity)


def _render(issued: IssuedPairingInvitation) -> bytes:
    bundle = _bundle(issued)
    return render_pairing_setup_page(
        bundle, pairing_deep_link(bundle), guided=True
    ).encode()


def _write_page(
    issued: IssuedPairingInvitation, previous: PairingPage | None
) -> PairingPage:
    data = _render(issued)
    if len(data) > _LIMIT:
        raise ValueError
    invitation = UUID(issued.invitation_id).hex
    path = _location(invitation)
    fd = os.open(
        path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, PRIVATE_FILE_MODE
    )
    try:
        os.fchmod(fd, PRIVATE_FILE_MODE)
        if os.write(fd, data) != len(data):
            raise OSError
        os.fsync(fd)
        info = os.fstat(fd)
        identity = FileIdentity.capture(path)
        require_path_identity(path, info)
    finally:
        os.close(fd)
    directory = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)
    return PairingPage(
        invitation=invitation,
        file=identity,
        digest=hashlib.sha256(data).hexdigest(),
        created_at=issued.created_at,
        expires_at=issued.expires_at,
        modified_ns=info.st_mtime_ns,
        changed_ns=info.st_ctime_ns,
        pending=True,
        replaces=previous.invitation if previous else None,
    )


def _read_page(page: PairingPage) -> bytes:
    path = _location(page.invitation)
    if page.file != FileIdentity.capture(path):
        raise ValueError
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if (
            info.st_uid != os.getuid()
            or info.st_nlink != 1
            or stat.S_IMODE(info.st_mode) != PRIVATE_FILE_MODE
            or (info.st_dev, info.st_ino) != (page.file.device, page.file.inode)
            or info.st_ctime_ns != page.changed_ns
            or info.st_mtime_ns != page.modified_ns
            or info.st_size > _LIMIT
        ):
            raise ValueError
        data = os.read(fd, _LIMIT + 1)
        require_path_identity(path, info)
        if (
            hashlib.sha256(data).hexdigest() != page.digest
            or os.fstat(fd).st_ctime_ns != page.changed_ns
        ):
            raise ValueError
        return data
    finally:
        os.close(fd)


def _material(record: Installation, page: PairingPage) -> IssuedPairingInvitation:
    data = _read_page(page)
    text = data.decode()
    match = re.search(r'<textarea id="pairing-url" readonly>([^<]+)</textarea>', text)
    code = re.search(r"<code>([A-Z2-9-]+)</code>", text)
    if not match:
        raise ValueError
    payload = pairing_invitation_from_deep_link(html.unescape(match[1]))
    if payload.expires_at != page.expires_at or payload.label != "iPhone":
        raise ValueError
    if record.transport == "direct":
        if (
            not code
            or not record.receiving
            or payload.transport != ReceiverTransport.DIRECT
            or payload.receiver_url != record.receiving.upload
        ):
            raise ValueError
    elif (
        code
        or not payload.mailbox_bootstrap
        or payload.mailbox_bootstrap.invitation_id != page.invitation
        or identity_scope(MailboxKeyStore.production().observe_identity())
        != record.native_identity
    ):
        raise ValueError
    issued = IssuedPairingInvitation(
        str(UUID(hex=page.invitation)),
        payload.label,
        payload.receiver_url,
        payload.redeem_url,
        payload.invitation_secret,
        code[1] if code else "",
        page.created_at,
        page.expires_at,
        payload.transport,
    )
    if _render(issued) != data:
        raise ValueError
    return issued


def _verify_credentials(record: Installation, issued: IssuedPairingInvitation) -> None:
    verify = (
        matches_direct_invitation
        if record.transport == "direct"
        else matches_native_invitation
    )
    with connect_query_database(
        Path(record.db_identity.path), existing_only=True
    ) as connection:
        record.verify()
        if not verify(connection, issued):
            raise ValueError


def _view(record: Installation, *, added: bool) -> PairingView:
    state = progress(record, added=added)
    page = record.selected(added=added)
    if page and state in {"issuing", "pending", "renewable"}:
        _ = _read_page(page)
        if page.pending:
            state = "issuing"
    scope = fingerprint(
        record.installation_id,
        record.db_identity.model_dump(),
        record.transport,
        record.native_identity,
        added,
        record.added_phones if added else record.primary_phone,
        page.invitation if page else None,
    )
    return PairingView(
        state,
        snapshot=scope,
        expires=page.expires_at if page else "",
        desktop=desktop_session(),
        command=installed_command("doctor"),
        native=record.transport == "icloud-mailbox",
        connect=installed_command("connect"),
    )


def _draft(record: Installation, *, added: bool, another: bool) -> Installation:
    previous = None if another else record.selected(added=added)
    if previous:
        _verify_credentials(record, _material(record, previous))
        if progress(record, added=added) != "renewable":
            raise ValueError
    if record.transport == "icloud-mailbox":
        draft = prepare_native_invitation()
    elif record.receiving:
        draft = prepare_direct_invitation(record.receiving.upload)
    else:
        raise ValueError
    page = _write_page(draft, previous)
    if added:
        phones = record.added_phones
        if not previous:
            phones = (*phones, secrets.token_hex(16))
        return record.model_copy(update={"added_page": page, "added_phones": phones})
    return record.model_copy(
        update={
            "pairing_page": page,
            "primary_phone": record.primary_phone or secrets.token_hex(16),
        }
    )


@checkpoint_phase()
def _issue(
    tx: SetupTransaction, record: Installation, state: str, inputs: PairingRequest
) -> PairingView:
    added = inputs.added
    if _view(record, added=added).state != state:
        raise ValueError
    if state != "issuing":
        record = _draft(record, added=added, another=inputs.another)
        tx.checkpoint(record)
    page = record.selected(added=added)
    if not page or not page.pending:
        raise ValueError
    issued = _material(record, page)
    if progress(record, added=added) == "issuing":
        reservation = (
            DirectReservation if record.transport == "direct" else NativeReservation
        )
        _ = create_pairing_invitation(
            tx.target,
            label=issued.label,
            receiver_url=issued.receiver_url,
            transport=issued.transport,
            now=datetime.fromisoformat(issued.created_at),
            invitation_secret=issued.invitation_secret,
            invitation_code=issued.invitation_code or None,
            reservation=reservation(
                issued.invitation_id,
                str(UUID(hex=page.replaces)) if page.replaces else None,
            ),
        )
    _verify_credentials(record, issued)
    saved = record.model_copy(
        update={
            ("added_page" if added else "pairing_page"): page.model_copy(
                update={"pending": False, "replaces": None}
            )
        }
    )
    tx.checkpoint(saved)
    return _view(saved, added=added)


def _open_page(path: Path) -> bool:
    if not desktop_session():
        return False
    if sys.platform == "darwin":
        from health_bridge.cli_setup_launchd import gui_available  # noqa: PLC0415

        if not gui_available():
            return False
        argv = ["/usr/bin/open", str(path)]
    else:
        argv = ["/usr/bin/gio", "open", str(path)]
    result = subprocess.run(  # noqa: S603  # nosec B603
        argv,
        check=False,
        timeout=5,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return result.returncode == 0


def _display(
    view: PairingView, record: Installation, inputs: Presentation
) -> PairingView:
    method = inputs.method
    page = record.selected(added=inputs.added)
    if not page or (view.native and method == "manual"):
        raise ValueError
    issued = _material(record, page)
    _verify_credentials(record, issued)
    if method == "qr":
        link = pairing_deep_link(_bundle(issued))
        output, columns, rows = terminal_qr(link, color="NO_COLOR" not in os.environ)
        size = os.get_terminal_size(_TTY)
        if size.columns < columns or size.lines < rows:
            return replace(view, state="small", columns=columns, rows=rows)
    else:
        output = (
            f"\n  Server  {issued.receiver_url}\n  Code    {issued.invitation_code}\n\n"
        )
    if not trusted_terminal() or progress(record, added=inputs.added) != "pending":
        return _view(record, added=inputs.added)
    _ = _read_page(page)
    if method == "open":
        return replace(
            view,
            state="shown" if _open_page(_location(page.invitation)) else "open_failed",
        )
    data = output.encode()
    if os.write(_TTY, data) != len(data):
        raise OSError
    return replace(view, state="shown")


def _finish(record: Installation, view: PairingView, *, added: bool) -> None:
    page = record.selected(added=added)
    if view.state == "received" and page:
        path = _location(page.invitation)
        if present(path):
            _ = _read_page(page)
            if progress(record, added=added) != "received":
                return
            if FileIdentity.capture(path) != page.file:
                raise ValueError
            path.unlink()


def _act(
    tx: SetupTransaction, record: Installation, inputs: PairingRequest
) -> PairingView:
    view = _view(record, added=inputs.added)
    if (
        inputs.snapshot != view.snapshot
        or not inputs.confirmed
        or not trusted_terminal()
    ):
        return PairingView("conflict")
    if isinstance(inputs, Finish):
        _finish(record, view, added=inputs.added)
        # Re-read the live mapping even when the page was already removed.
        return _view(record, added=inputs.added)
    allowed = {"empty", "issuing"}
    if inputs.another:
        if not inputs.added or type(inputs) is not PairingRequest:
            raise ValueError
        allowed = {"paired", "received", "inactive"}
    elif isinstance(inputs, Presentation):
        allowed = {"pending"}
    elif isinstance(inputs, Renewal):
        allowed = {"renewable"}
    if view.state not in allowed:
        return view
    if not (native_ready(record) if view.native else route_verified(record)):
        return replace(view, state="unavailable")
    if isinstance(inputs, Presentation):
        return _display(view, record, inputs)
    return _issue(tx, record, view.state, inputs)


def pairing(inputs: PairingObservation) -> PairingView:
    """The machine result contains no invitation payload or filesystem identifier."""
    record = None
    try:
        snapshot = inspect_installation()
        record = snapshot.installation
        if (
            snapshot.state != State.SAVED
            or not record
            or (record.transport == "icloud-mailbox" and not supported())
        ):
            return PairingView("conflict")
        if not isinstance(inputs, PairingRequest):
            return _view(record, added=inputs.added)
        if (
            (not record.receiving and record.transport == "direct")
            or not inputs.confirmed
            or not trusted_terminal()
        ):
            return PairingView("conflict")
        with setup_transaction(snapshot.db) as tx:
            if tx.saved != record:
                raise ValueError
            return _act(tx, record, inputs)
    except (
        DatabaseReadError,
        sqlite3.Error,
        subprocess.SubprocessError,
        MailboxKeyStoreError,
        HelperError,
    ):
        return PairingView(
            "unavailable", native=bool(record and record.transport == "icloud-mailbox")
        )
    except ERRORS:
        return PairingView("conflict")


def _redemption(
    cx: sqlite3.Connection, page: PairingPage
) -> tuple[str | None, str | None] | None:
    row = TypeAdapter[tuple[str | None, str | None] | None](
        tuple[str | None, str | None] | None
    ).validate_python(
        cx.execute(
            """select redeemed_at, revoked_at from pairing_invitations
        where pairing_invitation_id=? and created_at=? and expires_at=?
        and invitation_label='iPhone'""",
            (str(UUID(hex=page.invitation)), page.created_at, page.expires_at),
        ).fetchone()
    )
    if not row and not page.pending:
        raise ValueError
    return row


def owned_page(record: Installation, page: PairingPage) -> bool:
    """Reconcile a previously revoked page even after an interrupted unlink."""
    exists = present(_location(page.invitation))
    if exists:
        _ = _read_page(page)
    with connect_query_database(
        Path(record.db_identity.path), existing_only=True
    ) as cx:
        record.verify(allow_upgrade=record.removing)
        row = _redemption(cx, page)
    if exists:
        return True
    if row and row[0] is not None:
        return False
    if not record.removal_pending or (row and row[1] is None):
        raise ValueError
    return True


def retire_page(record: Installation, *, added: bool) -> Installation:
    """Retire only the exact unredeemed invitation, never an enrolled phone."""
    page = record.selected(added=added)
    if not page:
        return record
    path = _location(page.invitation)
    exists = present(path)
    if exists:
        _ = _read_page(page)
    identifier = str(UUID(hex=page.invitation))
    with connect_database(Path(record.db_identity.path), nonblocking=True) as cx:
        _ = cx.execute("begin immediate")
        record.verify(allow_upgrade=record.removing)
        row = _redemption(cx, page)
        enrolled = bool(row and row[0] is not None)
        if row and not enrolled and row[1] is None:
            if not exists:
                raise ValueError
            _ = cx.execute(
                """update pairing_invitations
                set revoked_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
                where pairing_invitation_id=? and redeemed_at is null
                and revoked_at is null""",
                (identifier,),
            )
    if exists:
        _ = _read_page(page)
        if FileIdentity.capture(path) != page.file:
            raise ValueError
        path.unlink()
    if enrolled:
        return record
    if added:
        return record.model_copy(
            update={"added_page": None, "added_phones": record.added_phones[:-1]}
        )
    return record.model_copy(update={"pairing_page": None, "primary_phone": None})
