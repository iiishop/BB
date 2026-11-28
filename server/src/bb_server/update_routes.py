"""Manual BB main updates on the existing local management origin."""

from bb_auth_contract import ContractError
from bb_auth_contract.admin import (
    PREFIX,
    CurrentUpdate,
    UpdateCheck,
    UpdateCheckRequest,
    UpdateExecute,
    UpdateTask,
)
from fastapi import Request


def register_update_routes(app, identity, runtime):
    metadata = {"x-implementation-stage": "DEA-539"}
    prefix = PREFIX + "/updates"

    @app.get(prefix + "/current", response_model=CurrentUpdate, openapi_extra=metadata)
    def update_current():
        if runtime is None:
            return CurrentUpdate(running_sha=None, task=None)
        return runtime.current()

    @app.post(prefix + "/check", response_model=UpdateCheck, openapi_extra=metadata)
    def update_check(body: UpdateCheckRequest, request: Request):
        if runtime is None:
            return UpdateCheck(
                state="unavailable", running_sha=None, main_sha=None, plan=None
            )
        return runtime.check()

    @app.post(prefix, response_model=UpdateTask, status_code=202, openapi_extra=metadata)
    def update_execute(body: UpdateExecute, request: Request):
        if runtime is None:
            raise ContractError(503, "update_unavailable", "未启用本机业务服务更新器")

        def authorize(db):
            session = identity._session(db, request.state.admin_token, identity.clock())
            identity._csrf(session, request.headers.get("x-csrf-token", ""))
            if session["must_change_password"]:
                raise ContractError(
                    403, "password_change_required", "请先修改管理员初始密码"
                )

        return runtime.admit(body, authorize)
