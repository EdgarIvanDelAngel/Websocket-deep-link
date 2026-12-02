from __future__ import annotations

import base64
import json
import socket
import threading
import time
from contextlib import contextmanager
from pathlib import Path

import httpx
import uvicorn
from websockets.sync.client import connect as ws_connect

from app import create_app


@contextmanager
def run_live_server(app):
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()

    config = uvicorn.Config(app, host="127.0.0.1", port=port, log_level="warning")
    server = uvicorn.Server(config)
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()

    base_url = f"http://127.0.0.1:{port}"
    for _ in range(40):
        try:
            r = httpx.get(f"{base_url}/health", timeout=0.5)
            if r.status_code == 200:
                break
        except Exception:
            time.sleep(0.1)
    try:
        yield base_url, f"ws://127.0.0.1:{port}/ws/v1/chat"
    finally:
        server.should_exit = True
        thread.join(timeout=5)


def _recv_until(ws, predicate, max_events: int = 15, timeout: float = 4.0):
    seen = []
    for _ in range(max_events):
        raw = ws.recv(timeout=timeout)
        ev = json.loads(raw)
        seen.append(ev)
        if predicate(ev):
            return ev, seen
    raise AssertionError(f"Expected WebSocket event not received. Seen: {seen}")


def test_two_client_realtime_chat_presence_typing_receipts_edit_delete_and_idempotency(
    tmp_path: Path,
) -> None:
    app = create_app(
        db_path=tmp_path / "test_chat.sqlite3",
        media_dir=tmp_path / "media",
        auth_secret="test-secret-key-for-automated-suite-32chars",
    )

    with run_live_server(app) as (http_url, ws_url), httpx.Client(
        base_url=http_url, timeout=5.0
    ) as client:
        # 1. Register Alice, Bob, and Mallory
        r_alice = client.post(
            "/api/v1/auth/register",
            json={
                "nombre": "Alice",
                "correo": "alice@test.local",
                "password": "password123",
            },
        )
        assert r_alice.status_code == 201
        alice_token = r_alice.json()["access_token"]
        alice_id = r_alice.json()["user"]["id"]

        r_bob = client.post(
            "/api/v1/auth/register",
            json={
                "nombre": "Bob",
                "correo": "bob@test.local",
                "password": "password123",
            },
        )
        assert r_bob.status_code == 201
        bob_token = r_bob.json()["access_token"]
        bob_id = r_bob.json()["user"]["id"]

        r_mallory = client.post(
            "/api/v1/auth/register",
            json={
                "nombre": "Mallory",
                "correo": "mallory@test.local",
                "password": "password123",
            },
        )
        assert r_mallory.status_code == 201
        mallory_token = r_mallory.json()["access_token"]

        # 2. Create 1:1 conversation between Alice and Bob
        conv_res = client.post(
            "/api/v1/conversations/direct",
            headers={"Authorization": f"Bearer {alice_token}"},
            json={"other_user_id": bob_id},
        )
        assert conv_res.status_code == 201
        conv_id = conv_res.json()["id"]

        # 3. Private deep link permission check: Mallory MUST receive 403
        forbidden = client.get(
            f"/api/v1/conversations/{conv_id}",
            headers={"Authorization": f"Bearer {mallory_token}"},
        )
        assert forbidden.status_code == 403

        # 4. Connect Alice and Bob simultaneously via real TCP WebSockets
        with ws_connect(
            ws_url, additional_headers={"Authorization": f"Bearer {alice_token}"}
        ) as ws_alice, ws_connect(
            ws_url, additional_headers={"Authorization": f"Bearer {bob_token}"}
        ) as ws_bob:
            users_res = client.get(
                "/api/v1/users", headers={"Authorization": f"Bearer {alice_token}"}
            )
            assert users_res.status_code == 200
            by_id = {u["id"]: u for u in users_res.json()}
            assert by_id[alice_id]["online"] is True
            assert by_id[bob_id]["online"] is True

            # Ping / Pong heartbeat
            ws_alice.send(json.dumps({"type": "connection.ping"}))
            pong, _ = _recv_until(
                ws_alice, lambda e: e.get("type") == "connection.pong"
            )
            assert pong["type"] == "connection.pong"

            # Typing indicator from Alice -> received by Bob
            ws_alice.send(
                json.dumps({"type": "typing.start", "conversacion_id": conv_id})
            )
            typing_ev, _ = _recv_until(
                ws_bob,
                lambda e: e.get("type") == "typing.start"
                and e.get("conversacion_id") == conv_id,
            )
            assert typing_ev["usuario_id"] == alice_id

            # Send message from Alice with id_cliente
            client_msg_id = "cli-msg-001"
            ws_alice.send(
                json.dumps(
                    {
                        "type": "message.send",
                        "id_cliente": client_msg_id,
                        "conversacion_id": conv_id,
                        "contenido": "Hola Bob en tiempo real",
                        "tipo": "texto",
                    }
                )
            )
            ack, _ = _recv_until(
                ws_alice,
                lambda e: e.get("type") == "message.ack"
                and e.get("id_cliente") == client_msg_id,
            )
            assert ack["duplicado"] is False
            server_msg_id = ack["id"]

            # Bob receives message.new without polling
            bob_new, _ = _recv_until(
                ws_bob,
                lambda e: e.get("type") == "message.new"
                and e.get("id_cliente") == client_msg_id,
            )
            assert bob_new["contenido"] == "Hola Bob en tiempo real"

            # Retry same id_cliente -> deduplicated ack, no second DB row
            ws_alice.send(
                json.dumps(
                    {
                        "type": "message.send",
                        "id_cliente": client_msg_id,
                        "conversacion_id": conv_id,
                        "contenido": "Hola Bob en tiempo real",
                        "tipo": "texto",
                    }
                )
            )
            dup_ack, _ = _recv_until(
                ws_alice,
                lambda e: e.get("type") == "message.ack"
                and e.get("id_cliente") == client_msg_id
                and e.get("duplicado") is True,
            )
            assert dup_ack["id"] == server_msg_id

            # Bob checks unread count (1 before reading)
            bob_convs = client.get(
                "/api/v1/conversations",
                headers={"Authorization": f"Bearer {bob_token}"},
            ).json()
            assert bob_convs[0]["unread_count"] == 1

            # Bob marks conversation as read -> Alice gets message.read & Bob's unread becomes 0
            ws_bob.send(json.dumps({"type": "message.read", "conversacion_id": conv_id}))
            read_ev, _ = _recv_until(
                ws_alice,
                lambda e: e.get("type") == "message.read"
                and e.get("id_cliente") == client_msg_id,
            )
            assert read_ev["leido_por"] == bob_id

            bob_convs_after = client.get(
                "/api/v1/conversations",
                headers={"Authorization": f"Bearer {bob_token}"},
            ).json()
            assert bob_convs_after[0]["unread_count"] == 0

            # Bob tries to edit Alice's message -> rejected
            ws_bob.send(
                json.dumps(
                    {
                        "type": "message.edit",
                        "id": server_msg_id,
                        "contenido": "Intento no autorizado",
                    }
                )
            )
            err_ev, _ = _recv_until(ws_bob, lambda e: e.get("type") == "error")
            assert "autor" in err_ev["detail"].lower()

            # Alice edits her own message -> Bob receives message.edit
            ws_alice.send(
                json.dumps(
                    {
                        "type": "message.edit",
                        "id": server_msg_id,
                        "contenido": "Hola Bob (editado)",
                    }
                )
            )
            edited_ev, _ = _recv_until(
                ws_bob,
                lambda e: e.get("type") == "message.edit"
                and e.get("id") == server_msg_id,
            )
            assert edited_ev["contenido"] == "Hola Bob (editado)"

            # Alice logically deletes her message -> Bob receives message.delete
            ws_alice.send(json.dumps({"type": "message.delete", "id": server_msg_id}))
            deleted_ev, _ = _recv_until(
                ws_bob,
                lambda e: e.get("type") == "message.delete"
                and e.get("id") == server_msg_id,
            )
            assert deleted_ev["eliminado"] is True
            assert deleted_ev["contenido"] == "Mensaje eliminado"

        # 5. Attachments over HTTP + restricted download + Group Invites & Revocation
        raw_file = b"documento de prueba adjunto"
        up_res = client.post(
            "/api/v1/attachments",
            headers={"Authorization": f"Bearer {alice_token}"},
            json={
                "conversacion_id": conv_id,
                "nombre": "nota.txt",
                "mime_type": "text/plain",
                "datos_base64": base64.b64encode(raw_file).decode("ascii"),
            },
        )
        assert up_res.status_code == 201
        att_url = up_res.json()["archivo_url"]

        assert (
            client.get(
                att_url, headers={"Authorization": f"Bearer {bob_token}"}
            ).content
            == raw_file
        )
        assert (
            client.get(
                att_url, headers={"Authorization": f"Bearer {mallory_token}"}
            ).status_code
            == 403
        )

        # Group conversation + Invite link + Revocation
        grp = client.post(
            "/api/v1/conversations/groups",
            headers={"Authorization": f"Bearer {alice_token}"},
            json={"nombre": "Equipo Proyecto 06", "participant_ids": [bob_id]},
        )
        assert grp.status_code == 201
        grp_id = grp.json()["id"]

        inv = client.post(
            f"/api/v1/conversations/{grp_id}/invites",
            headers={"Authorization": f"Bearer {alice_token}"},
            json={"expires_in_minutes": 60, "requiere_aprobacion": False},
        )
        assert inv.status_code == 201
        inv_token = inv.json()["token"]

        join_res = client.post(
            f"/api/v1/invites/{inv_token}/accept",
            headers={"Authorization": f"Bearer {mallory_token}"},
        )
        assert join_res.status_code == 200
        assert join_res.json()["status"] == "joined"

        rev_res = client.post(
            f"/api/v1/invites/{inv_token}/revoke",
            headers={"Authorization": f"Bearer {alice_token}"},
        )
        assert rev_res.status_code == 200
        after_rev = client.post(
            f"/api/v1/invites/{inv_token}/accept",
            headers={"Authorization": f"Bearer {bob_token}"},
        )
        assert after_rev.status_code == 410


def test_websocket_rejects_invalid_token_and_times_out_idle_client(
    tmp_path: Path,
) -> None:
    app = create_app(
        db_path=tmp_path / "test_ws_timeout.sqlite3",
        media_dir=tmp_path / "media",
        auth_secret="test-secret-key-for-automated-suite-32chars",
        heartbeat_ttl_seconds=0.4,
    )

    with run_live_server(app) as (http_url, ws_url), httpx.Client(
        base_url=http_url, timeout=5.0
    ) as client:
        r_a = client.post(
            "/api/v1/auth/register",
            json={
                "nombre": "User A",
                "correo": "a_timeout@test.local",
                "password": "password123",
            },
        )
        r_b = client.post(
            "/api/v1/auth/register",
            json={
                "nombre": "User B",
                "correo": "b_timeout@test.local",
                "password": "password123",
            },
        )
        assert r_a.status_code == 201 and r_b.status_code == 201
        token_a = r_a.json()["access_token"]
        id_a = r_a.json()["user"]["id"]
        token_b = r_b.json()["access_token"]

        # Invalid token must be rejected
        rejected = False
        try:
            with ws_connect(
                ws_url, additional_headers={"Authorization": "Bearer invalid.token"}
            ):
                pass
        except Exception:
            rejected = True
        assert rejected

        # Idle client A should be disconnected after heartbeat_ttl_seconds and B notified
        with ws_connect(
            ws_url, additional_headers={"Authorization": f"Bearer {token_b}"}
        ) as ws_b:
            with ws_connect(
                ws_url, additional_headers={"Authorization": f"Bearer {token_a}"}
            ) as ws_a:
                _recv_until(
                    ws_b,
                    lambda ev: ev.get("type") == "presence.update"
                    and ev.get("usuario_id") == id_a
                    and ev.get("online") is True,
                )
                # Keep B alive with a ping while A stays idle past 0.4s
                time.sleep(0.25)
                ws_b.send(json.dumps({"type": "connection.ping"}))
                _recv_until(ws_b, lambda ev: ev.get("type") == "connection.pong")
                _recv_until(
                    ws_b,
                    lambda ev: ev.get("type") == "presence.update"
                    and ev.get("usuario_id") == id_a
                    and ev.get("online") is False,
                    timeout=3.0,
                )
                assert ws_a is not None


def test_group_invite_approval_workflow_and_permissions(tmp_path: Path) -> None:
    app = create_app(
        db_path=tmp_path / "test_join_requests.sqlite3",
        media_dir=tmp_path / "media",
        auth_secret="test-secret-key-for-automated-suite-32chars",
    )

    with run_live_server(app) as (http_url, _), httpx.Client(
        base_url=http_url, timeout=5.0
    ) as client:
        def reg(name: str, email: str) -> tuple[str, str]:
            res = client.post(
                "/api/v1/auth/register",
                json={"nombre": name, "correo": email, "password": "password123"},
            )
            assert res.status_code == 201
            data = res.json()
            return data["access_token"], data["user"]["id"]

        admin_tok, _ = reg("Admin", "admin_jr@test.local")
        member_tok, member_id = reg("Member", "member_jr@test.local")
        req1_tok, req1_id = reg("Req One", "req1_jr@test.local")
        req2_tok, req2_id = reg("Req Two", "req2_jr@test.local")

        grp = client.post(
            "/api/v1/conversations/groups",
            headers={"Authorization": f"Bearer {admin_tok}"},
            json={"nombre": "Grupo Aprobación", "participant_ids": [member_id]},
        )
        assert grp.status_code == 201
        group_id = grp.json()["id"]

        inv = client.post(
            f"/api/v1/conversations/{group_id}/invites",
            headers={"Authorization": f"Bearer {admin_tok}"},
            json={"expires_in_minutes": 60, "requiere_aprobacion": True},
        )
        assert inv.status_code == 201
        inv_token = inv.json()["token"]

        # Invitación inexistente -> 404
        invalid_inv = client.post(
            "/api/v1/invites/token-inexistente/accept",
            headers={"Authorization": f"Bearer {req1_tok}"},
        )
        assert invalid_inv.status_code == 404

        # Req1 solicita acceso y repite sin duplicar
        acc1 = client.post(
            f"/api/v1/invites/{inv_token}/accept",
            headers={"Authorization": f"Bearer {req1_tok}"},
        )
        assert acc1.status_code == 200
        assert acc1.json()["status"] == "pending_approval"

        acc1_repeat = client.post(
            f"/api/v1/invites/{inv_token}/accept",
            headers={"Authorization": f"Bearer {req1_tok}"},
        )
        assert acc1_repeat.status_code == 200
        assert acc1_repeat.json()["status"] == "pending_approval"

        # Mientras esté pendiente, el backend debe bloquear acceso al grupo (403)
        assert (
            client.get(
                f"/api/v1/conversations/{group_id}",
                headers={"Authorization": f"Bearer {req1_tok}"},
            ).status_code
            == 403
        )

        # Un miembro no admin no puede listar, aprobar ni rechazar
        assert (
            client.get(
                f"/api/v1/conversations/{group_id}/join-requests",
                headers={"Authorization": f"Bearer {member_tok}"},
            ).status_code
            == 403
        )
        assert (
            client.post(
                f"/api/v1/conversations/{group_id}/join-requests/{req1_id}/approve",
                headers={"Authorization": f"Bearer {member_tok}"},
            ).status_code
            == 403
        )
        assert (
            client.post(
                f"/api/v1/conversations/{group_id}/join-requests/{req1_id}/reject",
                headers={"Authorization": f"Bearer {member_tok}"},
            ).status_code
            == 403
        )

        # Admin lista solicitudes pendientes (sin duplicados)
        listed = client.get(
            f"/api/v1/conversations/{group_id}/join-requests",
            headers={"Authorization": f"Bearer {admin_tok}"},
        )
        assert listed.status_code == 200
        reqs = listed.json()["join_requests"]
        assert len(reqs) == 1
        assert reqs[0]["usuario_id"] == req1_id
        assert reqs[0]["estado"] == "pending"

        # Admin aprueba a Req1
        approved = client.post(
            f"/api/v1/conversations/{group_id}/join-requests/{req1_id}/approve",
            headers={"Authorization": f"Bearer {admin_tok}"},
        )
        assert approved.status_code == 200
        assert approved.json()["status"] == "approved"

        # Aprobación repetida es idempotente; rechazo tras aprobación devuelve 409
        approved_again = client.post(
            f"/api/v1/conversations/{group_id}/join-requests/{req1_id}/approve",
            headers={"Authorization": f"Bearer {admin_tok}"},
        )
        assert approved_again.status_code == 200
        assert approved_again.json()["status"] == "already_approved"
        assert (
            client.post(
                f"/api/v1/conversations/{group_id}/join-requests/{req1_id}/reject",
                headers={"Authorization": f"Bearer {admin_tok}"},
            ).status_code
            == 409
        )

        # Solo tras aprobar, Req1 obtiene acceso real al grupo
        assert (
            client.get(
                f"/api/v1/conversations/{group_id}",
                headers={"Authorization": f"Bearer {req1_tok}"},
            ).status_code
            == 200
        )

        # Req2 solicita y Admin lo rechaza
        acc2 = client.post(
            f"/api/v1/invites/{inv_token}/accept",
            headers={"Authorization": f"Bearer {req2_tok}"},
        )
        assert acc2.status_code == 200
        assert acc2.json()["status"] == "pending_approval"

        rej2 = client.post(
            f"/api/v1/conversations/{group_id}/join-requests/{req2_id}/reject",
            headers={"Authorization": f"Bearer {admin_tok}"},
        )
        assert rej2.status_code == 200
        assert rej2.json()["status"] == "rejected"

        # Rechazo repetido -> already_rejected; aprobar tras rechazar -> 409
        assert (
            client.post(
                f"/api/v1/conversations/{group_id}/join-requests/{req2_id}/reject",
                headers={"Authorization": f"Bearer {admin_tok}"},
            ).json()["status"]
            == "already_rejected"
        )
        assert (
            client.post(
                f"/api/v1/conversations/{group_id}/join-requests/{req2_id}/approve",
                headers={"Authorization": f"Bearer {admin_tok}"},
            ).status_code
            == 409
        )

        # Usuario rechazado sigue bloqueado (403) y su enlace refleja estado rejected
        assert (
            client.get(
                f"/api/v1/conversations/{group_id}",
                headers={"Authorization": f"Bearer {req2_tok}"},
            ).status_code
            == 403
        )
        acc2_after = client.post(
            f"/api/v1/invites/{inv_token}/accept",
            headers={"Authorization": f"Bearer {req2_tok}"},
        )
        assert acc2_after.status_code == 200
        assert acc2_after.json()["status"] == "rejected"

        # Solicitud inexistente -> 404
        assert (
            client.post(
                f"/api/v1/conversations/{group_id}/join-requests/no-existe/approve",
                headers={"Authorization": f"Bearer {admin_tok}"},
            ).status_code
            == 404
        )


def test_sync_recover_returns_50_newest_in_chronological_order_and_incremental_since(
    tmp_path: Path,
) -> None:
    import sqlite3
    from datetime import datetime, timedelta, timezone

    db_file = tmp_path / "test_sync_recover.sqlite3"
    app = create_app(
        db_path=db_file,
        media_dir=tmp_path / "media",
        auth_secret="test-secret-key-for-automated-suite-32chars",
    )

    with run_live_server(app) as (http_url, ws_url), httpx.Client(
        base_url=http_url, timeout=5.0
    ) as client:
        r_a = client.post(
            "/api/v1/auth/register",
            json={
                "nombre": "Sync Alice",
                "correo": "sync_a@test.local",
                "password": "password123",
            },
        )
        r_b = client.post(
            "/api/v1/auth/register",
            json={
                "nombre": "Sync Bob",
                "correo": "sync_b@test.local",
                "password": "password123",
            },
        )
        assert r_a.status_code == 201 and r_b.status_code == 201
        tok_a = r_a.json()["access_token"]
        id_a = r_a.json()["user"]["id"]
        id_b = r_b.json()["user"]["id"]

        conv_res = client.post(
            "/api/v1/conversations/direct",
            headers={"Authorization": f"Bearer {tok_a}"},
            json={"other_user_id": id_b},
        )
        assert conv_res.status_code == 201
        conv_id = conv_res.json()["id"]

        with ws_connect(
            ws_url, additional_headers={"Authorization": f"Bearer {tok_a}"}
        ) as ws:
            # 1. Conversación sin mensajes
            ws.send(json.dumps({"type": "sync.recover"}))
            empty_ev, _ = _recv_until(
                ws, lambda ev: ev.get("type") == "sync.recovered"
            )
            assert empty_ev["messages"] == []

            # 2. Menos de 50 mensajes incluyendo marcas de tiempo iguales
            base_t = datetime(2026, 12, 1, 10, 0, 0, tzinfo=timezone.utc)
            with sqlite3.connect(db_file) as conn:
                for i in range(10):
                    # i=4 e i=5 comparten exactamente la misma marca temporal
                    offset = 4 if i == 5 else i
                    ts = (base_t + timedelta(minutes=offset)).isoformat()
                    conn.execute(
                        """
                        INSERT INTO messages (id, id_cliente, conversacion_id, remitente_id, contenido, tipo, fecha_creacion, fecha_actualizacion, eliminado)
                        VALUES (?, ?, ?, ?, ?, 'texto', ?, ?, 0)
                        """,
                        (f"srv-{i:02d}", f"cli-{i:02d}", conv_id, id_a, f"msg-{i:02d}", ts, ts),
                    )
                conn.commit()

            ws.send(json.dumps({"type": "sync.recover"}))
            under_50, _ = _recv_until(
                ws, lambda ev: ev.get("type") == "sync.recovered"
            )
            assert [m["contenido"] for m in under_50["messages"]] == [
                f"msg-{i:02d}" for i in range(10)
            ]

            # 3. Más de 50 mensajes (65 total): debe retornar los 50 más recientes (15..64) en orden ascendente
            with sqlite3.connect(db_file) as conn:
                for i in range(10, 65):
                    ts = (base_t + timedelta(minutes=i)).isoformat()
                    conn.execute(
                        """
                        INSERT INTO messages (id, id_cliente, conversacion_id, remitente_id, contenido, tipo, fecha_creacion, fecha_actualizacion, eliminado)
                        VALUES (?, ?, ?, ?, ?, 'texto', ?, ?, 0)
                        """,
                        (f"srv-{i:02d}", f"cli-{i:02d}", conv_id, id_a, f"msg-{i:02d}", ts, ts),
                    )
                conn.commit()

            ws.send(json.dumps({"type": "sync.recover"}))
            over_50, _ = _recv_until(
                ws, lambda ev: ev.get("type") == "sync.recovered"
            )
            assert len(over_50["messages"]) == 50
            assert [m["contenido"] for m in over_50["messages"]] == [
                f"msg-{i:02d}" for i in range(15, 65)
            ]

            # 4. Recuperación incremental con since=msg-60 -> devuelve msg-61..msg-64 sin duplicados
            since_ts = (base_t + timedelta(minutes=60)).isoformat()
            ws.send(json.dumps({"type": "sync.recover", "since": since_ts}))
            inc_ev, _ = _recv_until(
                ws, lambda ev: ev.get("type") == "sync.recovered"
            )
            assert [m["contenido"] for m in inc_ev["messages"]] == [
                f"msg-{i:02d}" for i in range(61, 65)
            ]


def test_security_secret_cors_and_no_query_token_auth(
    tmp_path: Path, monkeypatch
) -> None:
    import base64
    import pytest
    from app import create_access_token

    # 1. Arranque sin secreto HMAC debe fallar
    monkeypatch.delenv("CHAT_AUTH_SECRET", raising=False)
    with pytest.raises(RuntimeError):
        create_app(db_path=tmp_path / "no_secret.sqlite3", media_dir=tmp_path / "m1")

    # 2. Arranque con secreto corto, débil o de baja entropía debe fallar
    for bad_secret in (
        "short-secret",
        "local-dev-only-secret-change-in-prod",
        "a" * 40,
    ):
        with pytest.raises(RuntimeError):
            create_app(
                db_path=tmp_path / "bad_secret.sqlite3",
                media_dir=tmp_path / "m2",
                auth_secret=bad_secret,
            )

    # 3. Producción exige CHAT_ALLOWED_ORIGINS sin comodín '*'
    valid_secret = "valid-prod-secret-entropy-998877665544332211"
    with pytest.raises(RuntimeError):
        create_app(
            db_path=tmp_path / "prod_no_cors.sqlite3",
            media_dir=tmp_path / "m3",
            auth_secret=valid_secret,
            app_env="production",
            allowed_origins=[],
        )
    with pytest.raises(RuntimeError):
        create_app(
            db_path=tmp_path / "prod_star_cors.sqlite3",
            media_dir=tmp_path / "m4",
            auth_secret=valid_secret,
            app_env="production",
            allowed_origins=["*"],
        )

    # 4. Arranque válido con CORS estricto
    app = create_app(
        db_path=tmp_path / "sec_ok.sqlite3",
        media_dir=tmp_path / "media_sec",
        auth_secret=valid_secret,
        app_env="production",
        allowed_origins=["https://app.ejemplo.test"],
    )

    with run_live_server(app) as (http_url, ws_url), httpx.Client(
        base_url=http_url, timeout=5.0
    ) as client:
        # CORS: origen autorizado permitido; origen no autorizado rechazado
        preflight_ok = client.options(
            "/health",
            headers={
                "Origin": "https://app.ejemplo.test",
                "Access-Control-Request-Method": "GET",
            },
        )
        assert preflight_ok.headers.get("access-control-allow-origin") == "https://app.ejemplo.test"

        preflight_bad = client.options(
            "/health",
            headers={
                "Origin": "https://evil.example",
                "Access-Control-Request-Method": "GET",
            },
        )
        assert "access-control-allow-origin" not in preflight_bad.headers

        # Registrar 2 usuarios + conversación + adjunto PNG mínimo
        r_a = client.post(
            "/api/v1/auth/register",
            json={"nombre": "Sec A", "correo": "sec_a@test.local", "password": "password123"},
        )
        r_b = client.post(
            "/api/v1/auth/register",
            json={"nombre": "Sec B", "correo": "sec_b@test.local", "password": "password123"},
        )
        r_out = client.post(
            "/api/v1/auth/register",
            json={"nombre": "Sec Out", "correo": "sec_out@test.local", "password": "password123"},
        )
        assert r_a.status_code == 201 and r_b.status_code == 201 and r_out.status_code == 201
        tok_a = r_a.json()["access_token"]
        id_a = r_a.json()["user"]["id"]
        id_b = r_b.json()["user"]["id"]
        tok_out = r_out.json()["access_token"]

        conv = client.post(
            "/api/v1/conversations/direct",
            headers={"Authorization": f"Bearer {tok_a}"},
            json={"other_user_id": id_b},
        )
        assert conv.status_code == 201
        conv_id = conv.json()["id"]

        png_bytes = bytes([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        att = client.post(
            "/api/v1/attachments",
            headers={"Authorization": f"Bearer {tok_a}"},
            json={
                "conversacion_id": conv_id,
                "nombre": "foto.png",
                "mime_type": "image/png",
                "datos_base64": base64.b64encode(png_bytes).decode("ascii"),
            },
        )
        assert att.status_code == 201
        att_url = att.json()["archivo_url"]

        # REST y adjuntos rechazan ?token= en query string y solo aceptan Authorization header
        assert client.get(f"/api/v1/auth/me?token={tok_a}").status_code == 401
        assert client.get(f"{att_url}?token={tok_a}").status_code == 401
        assert client.get(att_url).status_code == 401
        assert (
            client.get(att_url, headers={"Authorization": f"Bearer {tok_out}"}).status_code
            == 403
        )
        att_ok = client.get(att_url, headers={"Authorization": f"Bearer {tok_a}"})
        assert att_ok.status_code == 200
        assert att_ok.content == png_bytes

        # WebSocket rechaza ?token= en query string, token ausente, inválido o expirado
        expired_tok = create_access_token(
            id_a, "sec_a@test.local", "Sec A", valid_secret, ttl_seconds=-10
        )
        for bad_attempt in (
            f"{ws_url}?token={tok_a}",
            ws_url,
        ):
            failed = False
            try:
                with ws_connect(bad_attempt):
                    pass
            except Exception:
                failed = True
            assert failed

        for bad_header in (
            "Bearer invalid.token.value",
            f"Bearer {expired_tok}",
        ):
            failed = False
            try:
                with ws_connect(ws_url, additional_headers={"Authorization": bad_header}):
                    pass
            except Exception:
                failed = True
            assert failed

        # WebSocket con header Authorization válido conecta sin problemas
        with ws_connect(
            ws_url, additional_headers={"Authorization": f"Bearer {tok_a}"}
        ) as ws_ok:
            ws_ok.send(json.dumps({"type": "connection.ping"}))
            pong, _ = _recv_until(ws_ok, lambda ev: ev.get("type") == "connection.pong")
            assert pong["type"] == "connection.pong"


def test_assetlinks_json_structure_package_and_sha256_validation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    app = create_app(
        db_path=tmp_path / "assetlinks.sqlite3",
        media_dir=tmp_path / "media_al",
        auth_secret="valid-assetlinks-secret-entropy-99887766554433",
        app_env="development",
    )

    valid_fp = ":".join(["aa"] * 32)
    monkeypatch.delenv("ANDROID_APP_PACKAGE", raising=False)
    monkeypatch.setenv("ANDROID_SHA256_CERT_FINGERPRINTS", f" {valid_fp} , invalid-fp ")

    with run_live_server(app) as (http_url, _), httpx.Client(
        base_url=http_url, timeout=5.0, follow_redirects=False
    ) as client:
        resp = client.get("/.well-known/assetlinks.json")
        assert resp.status_code == 200
        assert resp.headers.get("content-type", "").startswith("application/json")
        data = resp.json()
        assert isinstance(data, list) and len(data) == 1
        assert data[0]["relation"] == ["delegate_permission/common.handle_all_urls"]
        target = data[0]["target"]
        assert target["namespace"] == "android_app"
        assert target["package_name"] == "com.edgar.realtimechat"
        assert target["sha256_cert_fingerprints"] == [valid_fp.upper()]
