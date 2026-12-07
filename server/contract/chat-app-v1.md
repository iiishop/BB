# Chat application API v1 (DEA-546 rev 0)

The application uses its existing BB Bearer token. Chat locality is private to the server. A conversation reference remains `{"type":"group"|"direct","id":"…"}`. Group IDs are `group:<32 lowercase hex>`. Direct IDs are `dm:<low account>:<high account>` or `dm:<64 lowercase hex>`. Treat the ID as opaque and persist the returned reference. An account and a group number are display/lookup values and can collide. Use the returned conversation ID for navigation and the opaque `user_id` for identity comparisons. The current user's value is available at `GET /chat/app/me`, returning `{"user_id":"…"}`.

## Conversations and messages

| Method and path | Input | Output |
| --- | --- | --- |
| GET /chat/app/conversations | `after_id` (default empty), `limit` (1–100) | Existing shared conversation page (`items,next_cursor`). Every entry includes `send_capability`. Direct entries also include `peer_user_id`, `avatar_url`, `avatar_version`. |
| GET /chat/app/conversations/{id}/messages | Existing `after_position`, `before_position`, `limit` query fields | Existing message page (`items,next_position,has_more`) plus `send_capability`. Follow the returned cursor and `has_more`, since the server may cap a page below the requested size. |
| POST /chat/app/messages | Existing `SendMessage` JSON, with the returned `conversation` address. Each selected inline mention or mention range may include its `user_id`. | Existing message shape. |
| POST /chat/app/messages/attachments | Existing `SendAttachment` JSON with the returned `conversation`. | Existing message shape. |
| GET /chat/app/messages/{message_id} | Message ID | Existing message shape. |
| GET /chat/app/messages/{message_id}/context | Existing `before_limit`, `after_limit` and optional `conversation_id` to match the anchor | Existing message context shape. Federated direct context includes the full `conversation` reference. |
| POST /chat/app/media | Same multipart fields as /media (`file`, `conversation_id` or `target_account`, optional `cover_media_id`). | Existing Media shape. |
| GET /chat/app/media/{media_id} | Optional `variant` and Range, as on /media | Original or thumbnail bytes, with normal authenticated media handling. |
| GET /chat/app/media/{media_id}/metadata | Media ID | Existing Media shape. |

The app uploads through `POST /chat/app/media`. The original upload endpoint remains available to existing callers. For user-authored messages, `sender_id` identifies the sender, `sender_username` is available where resolved, and direct messages may additionally include `target_user_id`. Existing body, attachment, reply and system message DTOs remain valid. A system message imported as plain text uses `system.type = "text"` with the usual top-level `text`. The existing message association header applies to local operation IDs. Use the same client nonce when retrying an ambiguous send. The server owns peer transport and background catch-up. Refresh the normal conversation/history view to observe changes that arrive between app events.

Rendered inline image blocks can include `filename`, `byte_size`, `width` and `height`. Image media metadata exposes the same display dimensions in pixels after applying EXIF orientation. The fields are optional for older media, and the image block sent in `SendMessage` still takes only its media reference and optional Markdown source. An authorized receiver can read the image and video-cover metadata recorded with the message through `/chat/app/media/{media_id}/metadata` while the media source is offline. The original download can still return `503 sender_server_offline` for an uncached federated direct attachment. The client can retain the original filename, byte size and aspect ratio in its placeholder and retry the download. Metadata follows the same message authorization and recall rules as the media.

`send_capability` is always an object with these fields:

```json
{"can_send":false,"reason":"unpaired","message":"当前连接已解除，暂时无法发送消息。"}
```

When enabled, `reason` and `message` are null. For a disabled composer, render the service-provided `message` verbatim and treat `reason` as extensible. An unpaired group, a lost membership, or a dissolved group uses the relevant access reason and rejects send with HTTP 409 and `{"error":{"code":"send_unavailable","message":"…","fields":[]},"send_capability":{…}}`.

Temporary connection failures leave the capability enabled. An unsuccessful attempt caused by a temporarily unavailable upstream or a membership check still awaiting verification returns HTTP 503 with the ordinary application error envelope, `{"error":{"code":"upstream_unavailable","message":"…","fields":[]}}`. Use the normal failed-message retry with the original `client_nonce` and content. The application does not need to inspect the group's location or introduce another queue. The sending authority still checks the current pairing and membership before it commits.

History during temporary connection failures uses the last authorized local copy. The existing local history and access-revoked event semantics still apply. A removed member can read a frozen copy of previously authorized messages and media already downloaded by the server. A new membership epoch or group dissolution discards the frozen copy.

The app reads and updates mention and reply alerts through `POST /chat/app/alerts/summary`, `POST /chat/app/alerts/list`, and `POST /chat/app/alerts/mark_seen`. Requests and responses match the existing corresponding alert endpoints and accept all application conversation IDs.

## Recall

`POST /chat/app/messages/{message_id}/recall` accepts the existing full `conversation` reference. The sender has 120 seconds from the authority's committed message timestamp. The current group owner can recall any user-authored message in that group. Retrying as the successful operator returns the same recall stamp. A different operator receives `message_already_recalled` if they are otherwise authorized.

The business projection retains position and sender metadata and returns `status: "recalled"` and `recall`. It omits the original body, attachments and quoted preview. A reply that quotes a recalled message returns `reply_to.recalled: true` with the unavailable preview. `message.recalled` in the existing replay stream names the full conversation and message ID for cache invalidation. The recall response supplies `reedit_until` only for a still-eligible sender recalling their own text-only message. The caller may reuse the text it already has until that deadline.

When a non-authoritative sender cannot reach the authority, a recall of the sender's own cached message can return `pending: true` with `reedit_until: null`. A pending direct recall hides the message for the sender. A pending group recall hides the message for local group members with an active grant verified for the same pairing generation and permission to read that message position. The hidden projection includes `recall_state: "pending"` and omits the body, quote previews and media. Frozen histories outside that grant retain their existing access rules.

The server retries the request. The local event stream emits `message.recall_pending` and then `message.recalled` on confirmation or `message.recall_failed` on rejection, with the conversation and message ID for cache refresh. On rejection, the initiator's message carries `recall_state: "failed"` and `recall_error`. Other eligible local group members refresh the message and its references on the failure event. The original and media become available only where the viewer can still read that history. The failure event carries `error_code`.

The separate management listener exposes a scoped recall list and a single-record lookup at `/admin/api/chat/recalls`. The authority and initiating instance may return their retained audit original on lookup. A synchronized receiver's record carries the recall metadata and `original: null`.

## Group announcements

`POST /chat/app/groups/announcements` accepts the full group `conversation` reference and a tagged `command`. Current members can use `list` and `get`. The current owner can use `publish`, `update` and `delete` with an operation ID. Results use the `page`, `announcement` or `deleted` discriminator. Lists sort by `created_at DESC, id DESC` and return the cursor for the next page. Edits retain the initial publish timestamp.

Attach image IDs from the scoped group upload and fetch each variant at `GET /chat/app/groups/{conversation_id}/announcements/{announcement_id}/images/{media_id}`. This endpoint checks live membership and the current announcement reference on every request. Publish appends a `group.announcement_published` system item. The `group.announcement_changed` replay event identifies the announcement and mutation so consumers can refresh or remove their private copies.

Guarded Agent clients can stage a PNG, JPEG or WebP using `POST /v2/groups/announcements/images/stage` and the standard expected identity and owner capability. The JSON carries `conversation`, `filename`, `mime_type` and raw padded standard `base64`. The image may be up to 32 MiB decoded. The returned `media_id` is ready for the announcement command's `image_ids`. Only the current group owner may stage an image. The server counterpart is `POST /chat/app/groups/announcements/images/stage`; it reuses group media staging without attaching a chat message.

`POST /v2/groups/announcements/images/read` and its `/chat/app` counterpart take the full group reference, `announcement_id`, `media_id` and optional `variant` (`original` or `thumb`). The reply carries `mime_type` and `base64`. Each read checks current membership and the association on that announcement. The guarded `list_conversations` returns the opaque federated direct address unchanged. Clients pass the returned address to `read_messages`, `get_context` and `recall_message` instead of deriving it from display account numbers.

## Directory, groups and notices

JSON POST inputs and outputs use the existing group DTO field names unless specified below.

| Method and path | Input | Output |
| --- | --- | --- |
| POST /chat/app/users/search | `query`, optional `cursor`, `limit` | `{items,next_cursor}` across the directory. Each item has DirectoryUser fields plus `user_id` and a direct `conversation` (null for the caller). |
| GET /chat/app/users | Optional `cursor`, `limit` | Existing UserPage with the same extra user fields. The latest message preview includes `sender_id`. |
| GET /chat/app/users/{user_id}/profile | Selected opaque user ID | Existing Profile shape. A null signature means the account has no signature. |
| GET /chat/app/users/{user_id}/cover | Selected opaque user ID and optional `If-None-Match` | Existing authenticated cover response, including its ETag and default flag. Returns the packaged default if the account has no custom cover. |
| POST /chat/app/groups/search | `group_number` | `{items:[GroupProfile,…]}`. Open a selected row using its conversation reference, even when the displayed number is shared. |
| POST /chat/app/groups/profile | `conversation` | Existing GroupProfile plus `send_capability`. Includes `X-BB-Group-Profile-Revision` for the existing versioned group snapshot. |
| POST /chat/app/groups/members | `conversation`, optional `cursor`, `limit`, `include_counts` | Existing GroupMemberPage with opaque `next_cursor` and `user_id` on each member. |
| POST /chat/app/groups/invite | `conversation`, `user_ids` | Existing GroupRequests. |
| POST /chat/app/groups/apply | `conversation` | Existing GroupRequests. |
| POST /chat/app/groups/remove_member | `conversation`, `user_id` | GroupProfile, including `send_capability`. |
| POST /chat/app/groups/leave | `conversation` | GroupProfile, including `send_capability`. |
| POST /chat/app/groups/dissolve | `conversation` | GroupProfile, including `send_capability`. |

Use the selected `user_id` for both profile and cover reads. The user's home instance applies the existing visibility rule for authenticated users and reads its current signature and display cover. Both peers need the updated directory read operations to serve these fields. Pairing removal returns an access error, unknown or retired users return HTTP 404, and an unavailable home returns HTTP 502. A cover request checks access before honoring `If-None-Match`. The directory projection continues to store the selected identity and basic card fields.

The group home evaluates `can_invite` with the current membership and the owner's member-invitation setting. Only the owner sees `allow_member_invites`. An invite rechecks the same policy at commit and uses the ordinary group invitation notice. The existing direct pairing requirement between the group home and an invitee's home still applies.

Group creation and profile updates retain `/chat/groups/create` and `/chat/groups/update` with their current strictly typed requests. Use each profile or row's avatar URL as returned. A missing avatar URL is represented as the empty string.

Applications and invitations are ordinary `group_application` and `group_invitation` notices in `POST /chat/notices/list` and use the existing `mark_read`, `execute_action`, and notice event routes. The optional existing number-based link is complemented by `link:{type:"conversation",id:"group_…"}` for projected groups. Map that link to a group conversation by replacing the first underscore with a colon. Messages and pending snapshots are exposed only to the authenticated viewer allowed to read them.

The app keeps the existing MCP/DSH tool schemas and permissions. Two updated peers are required for the new signed rich-message presentation and attachment transfer. Pairing, delivery positions, nonce replay, and synchronization retain their existing mechanisms.

## Conversation notification preferences

Use Bearer authentication for the routes below. The server resolves the
conversation against the caller's current access and returns the canonical
`AppConversationRef`. Inaccessible conversations return `404 not_found`.

- `GET /chat/app/conversations/{conversation_id}/notification-preference` returns
  `{conversation, muted, revision}`. The default is `muted: false, revision: 0`.
- `PUT` on the same path accepts `{muted, expected_revision, operation_id}`.
  A revision conflict returns `409 revision_conflict` with `current` in the
  GET response shape. Retrying the same operation and request returns its
  original receipt. Reusing the operation ID with a changed request returns
  `409 idempotency_conflict`. An unchanged value returns the current revision.
  Clearing a saved mute advances the revision and keeps a `muted: false` row.
- `GET /chat/app/conversations/notification-preferences` returns
  `{items, event_id}` from one snapshot. Authorized stored rows appear in
  `items`. Missing entries use the default. To rebuild after a lost cursor,
  replace the cache with the snapshot and replay after `event_id`.
  Also refresh the relevant preference when access is regained. A new
  federation pairing starts with the default for its remote conversations.

Set `include_notification_preferences=true` on `GET /events/head`, `GET /events`
and the `/events` WebSocket. Use the same options when obtaining the head and
replaying. Keep `include_groups`, `include_federation` and `include_calls` enabled
to receive their respective sources. Treat the socket as a replay hint and
advance the durable cursor with the HTTP page's `next_event_id`.

- `conversation.notification_preference_changed` adds
  `{conversation, muted, revision}` to the usual event envelope.
- Message events add `direction: incoming | outgoing | system`. Group
  messages add `mention: self | none`, derived from committed member
  selections. Federated direct messages report `mention: none`.
- `group.enrollment_notice` adds `notice_id`, `request_id`, `kind`, `state`,
  `revision`, `action` and the canonical group `target`. Use the request and
  target to merge an application or result and use `action: cancel` to
  withdraw it after read, processing or invalidation.
- `space.interaction_notice` adds `notice_id`, `interaction_kind`,
  `post_ref`, `comment_ref`, `actor_ref`, `revision` and `action`.
  An aggregate may return `show` for its first delivery and `update` after
  the initial delivery. A `cancel` uses the same notice ID and omits access
  to the target. Both notice event families use the normal `occurred_at`
  envelope field and support `show | update | cancel`.
- Voice events retain `call.incoming` and `call.changed`. Apply the current
  `call.state_version`, `state` and `expires_at` for the canonical
  direct `conversation`. Continue to check authoritative call state when
  accepting or recovering a call.

The business API owns these preferences. The existing local Dart `/v2`
contract and MCP tool set continue to expose their existing business actions.
