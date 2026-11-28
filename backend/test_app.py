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
        auth_secret="test-secret-key",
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
        auth_secret="test-secret-key",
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
