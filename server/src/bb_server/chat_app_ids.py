"""Stable application identifiers derived from internal canonical references."""

import hashlib


def opaque_id(home, value):
    return hashlib.sha256(f"{home}/{value}".encode("ascii")).hexdigest()


def user_id(ref):
    return opaque_id(ref.instance_id, ref.user_id)


def projected_group_id(home, group):
    return "group:" + opaque_id(home, group)[:32]


def group_address(local, ref):
    if ref.instance_id == local:
        return ref.group_id
    return projected_group_id(ref.instance_id, ref.group_id)
