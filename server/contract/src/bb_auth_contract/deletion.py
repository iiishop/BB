"""Explicit targets for server-side account deletion and admin group dissolution."""

from . import ContractError, field_error
from .chat import Account
from .conversation import GroupNumber
from .wire import Wire

SELF_DELETE_PATH = "/me/account/delete"


class ConfirmAccountDeletion(Wire):
    confirm_account: Account


class ConfirmGroupDissolution(Wire):
    confirm_group_number: GroupNumber


def require_confirmation(field, confirmed, target):
    if confirmed != target:
        message = "确认号码与目标不一致"
        raise ContractError(
            422,
            "confirmation_mismatch",
            message,
            [field_error(field, "confirmation_mismatch", message)],
        )
