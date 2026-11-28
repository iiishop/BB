"""Source-authorized bytes and a two-device cache contract probe."""

import base64
import hashlib
import io

from bb_auth_contract.federation_media import CHUNK_BYTES
from PIL import Image
from test_federation import DOMAINS
from test_federation_chat import _decide, _history
from test_federation_directory import ACCOUNT, SECOND, _call, _group, _login, _post
from test_federation_recovery import recovery_nodes

from bb_server.storage import connection


def _upload(api, auth, group, filename, contents, mime):
    response = api.post(
        "/media",
        headers=auth,
        data={"conversation_id": group["group_id"]},
        files={"file": (filename, contents, mime)},
    )
    assert response.status_code == 200, response.text
    return response.json()


def _attachment(api, auth, group, nonce, identifier):
    return _post(
        api,
        "/messages/attachments",
        {
            "conversation": {"id": group["group_id"], "type": "group"},
            "client_nonce": nonce,
            "media_id": identifier,
        },
        auth,
    )


def _device_read(api, auth, query, path):
    if path.exists():
        return ("cached", path.read_bytes())
    collected = bytearray()
    while True:
        result = _call(api, "/groups/media", {**query, "offset": len(collected)}, auth)
        data = base64.b64decode(result["base64"], validate=True)
        assert result["offset"] == len(collected)
        assert hashlib.sha256(data).hexdigest() == result["sha256"]
        collected.extend(data)
        if result["complete"]:
            assert len(collected) == result["media"]["byte_size"]
            path.write_bytes(collected)
            return ("downloaded", bytes(collected))


def test_media_read_uses_source_message_and_viewer_grant(tmp_path):
    with recovery_nodes(tmp_path) as (nodes, _, apis, _, bindings, routes, _, _):
        a, b, _ = nodes
        ap, bp, cp = apis
        ah, a2, bh, ch = (
            _login(ap, ACCOUNT),
            _login(ap, SECOND),
            _login(bp, ACCOUNT),
            _login(cp, ACCOUNT),
        )
        group = {
            "instance_id": bindings[1]["identity"]["instance_id"],
            "group_id": _group(b, bp, bh, "40000001", "媒体群"),
        }
        old_media = _upload(
            bp, bh, group, "old.bin", b"private before join", "application/octet-stream"
        )
        old = _attachment(bp, bh, group, "old-attachment", old_media["media_id"])
        _decide(bp, bh, _call(ap, "/groups/apply", {"group": group}, ah))
        payload = bytes(range(251)) * (CHUNK_BYTES // 251 + 500)
        current = _upload(
            bp, bh, group, "current.bin", payload, "application/octet-stream"
        )
        item = _attachment(bp, bh, group, "new-attachment", current["media_id"])
        query = {
            "group": group,
            "message_id": item["id"],
            "media_id": current["media_id"],
        }
        assert _history(ap, ah, group)["items"][0]["segments"] == [
            {"type": "media", "media": current}
        ]
        _call(
            ap,
            "/groups/media",
            {**query, "message_id": old["id"], "media_id": old_media["media_id"]},
            ah,
            404,
        )
        _call(
            ap, "/groups/media", {**query, "media_id": old_media["media_id"]}, ah, 404
        )
        _call(cp, "/groups/media", query, ch, 404)
        _decide(bp, bh, _call(ap, "/groups/apply", {"group": group}, a2))
        _call(ap, "/groups/media", query, a2, 404)
        _call(ap, "/groups/media", {**query, "offset": len(payload)}, ah, 416)

        png = io.BytesIO()
        Image.new("RGB", (16, 16), "blue").save(png, format="PNG")
        picture = _upload(bp, bh, group, "picture.png", png.getvalue(), "image/png")
        mixed = _post(
            bp,
            "/messages",
            {
                "conversation": {"id": group["group_id"], "type": "group"},
                "client_nonce": "mixed",
                "content": [
                    {"type": "text", "text": "图前"},
                    {"type": "image", "media_id": picture["media_id"]},
                    {"type": "text", "text": "图后"},
                ],
            },
            bh,
        )
        mixed_history = next(
            m for m in _history(ap, ah, group)["items"] if m["id"] == mixed["id"]
        )
        assert mixed_history["segments"] == [
            {"type": "text", "text": "图前"},
            {"type": "media", "media": picture},
            {"type": "text", "text": "图后"},
        ]

        first, second = tmp_path / "device-one.bin", tmp_path / "device-two.bin"
        assert _device_read(ap, ah, query, first) == ("downloaded", payload)
        assert not second.exists()
        with connection(a.database) as db:
            assert db.execute("SELECT count(*) FROM media").fetchone()[0] == 0
        assert not list((a.root / "media").glob("*"))
        routes.pop(DOMAINS[1])
        assert _device_read(ap, ah, query, first) == ("cached", payload)
        assert (
            _call(ap, "/groups/media", query, ah, 502)["error"]["code"]
            == "federation_media_unavailable"
        )
        assert not second.exists()
