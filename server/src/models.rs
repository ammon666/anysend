use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UserInfo {
    pub user_id: String,
    pub username: String,
    pub display_name: String,
    pub role: String,
    pub ntfy_topic: String,
    pub created_at: i64,
    /// 自定义头像版本：0 = 未设置（客户端用用户名生成默认头像）；
    /// >0 对应静态资源 /avatars/<user_id>.v<version>.png
    pub avatar_version: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceInfo {
    pub device_id: String,
    pub user_id: String,
    pub device_name: String,
    pub platform: String,
    pub public_key: String,
    pub iroh_endpoint_id: Option<String>,
    pub last_seen_at: i64,
    pub online: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DirectoryUser {
    pub user_id: String,
    pub username: String,
    pub display_name: String,
    pub role: String,
    pub online: bool,
    pub avatar_version: i64,
    pub devices: Vec<DeviceInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GroupInfo {
    pub group_id: String,
    pub name: String,
    pub created_by: String,
    pub member_user_ids: Vec<String>,
    pub created_at: i64,
}

// ============================== 账号体系 v2 ==============================
// 注册只认数据库邀请码（/register 网页完成），客户端凭「绑定 Token」绑定设备。
// ADMIN_TOKEN 只用于管理后台会话，不参与注册/绑定流程。

#[derive(Debug, Deserialize)]
pub struct WebRegisterRequest {
    pub invite_code: String,
    pub username: String,
    pub password: String,
}

#[derive(Debug, Deserialize)]
pub struct UserLoginRequest {
    pub username: String,
    pub password: String,
}

#[derive(Debug, Deserialize)]
pub struct BindDeviceRequest {
    pub binding_token: String,
    pub device_name: Option<String>,
    pub platform: String,
    pub public_key: String,
    pub iroh_endpoint_id: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct BindDeviceResponse {
    pub user: UserInfo,
    pub device: DeviceInfo,
    pub device_token: String,
    pub relay_url: String,
    pub ntfy_public_url: String,
    pub ntfy_topic: String,
}

#[derive(Debug, Deserialize)]
pub struct ChangeUsernameRequest {
    pub username: String,
}

#[derive(Debug, Deserialize)]
pub struct ChangePasswordRequest {
    pub old_password: String,
    pub new_password: String,
}

#[derive(Debug, Deserialize)]
pub struct RenameDeviceRequest {
    pub device_name: String,
}

#[derive(Debug, Deserialize)]
pub struct CreateBindingTokenRequest {
    pub device_name: String,
}

#[derive(Debug, Serialize)]
pub struct BindingTokenInfo {
    pub token_id: String,
    pub device_name: String,
    pub expire_at: i64,
    pub created_at: i64,
}

/// binding_tokens 表未使用行的只读展示
#[derive(Debug, Clone, Serialize)]
pub struct BindingTokenRow {
    pub token_id: String,
    pub device_name: String,
    pub created_at: i64,
    pub expire_at: i64,
}

#[derive(Debug, Deserialize)]
pub struct CreateInviteRequest {
    pub max_uses: Option<i64>,
    pub note: Option<String>,
    pub expire_hours: Option<i64>,
}

#[derive(Debug, Serialize)]
pub struct InviteInfo {
    pub code: String,
    pub max_uses: i64,
    pub used_count: i64,
    pub note: String,
    pub expire_at: i64,
    pub created_at: i64,
}

#[derive(Debug, Deserialize)]
pub struct CreateGroupRequest {
    pub name: String,
    pub member_user_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnvelopePayload {
    pub msg_id: String,
    pub from_user_id: String,
    pub from_device_id: String,
    pub from_display_name: String,
    /// 发送方设备名：同一账号多台设备互相发送时用于区分来源
    #[serde(default)]
    pub from_device_name: String,
    pub to_user_id: Option<String>,
    pub group_id: Option<String>,
    /// "e2ee" | "plaintext_system"
    pub envelope_mode: String,
    /// "text" | "file_offer" | "webhook"
    pub msg_type: String,
    pub sender_pubkey: String,
    pub wrapped_key: String,
    pub nonce: String,
    pub ciphertext: String,
    pub created_at: i64,
}

#[derive(Debug, Deserialize)]
pub struct SendMessageRequest {
    pub msg_id: String,
    pub to_device_id: String,
    pub to_user_id: Option<String>,
    pub group_id: Option<String>,
    pub envelope_mode: Option<String>,
    pub msg_type: Option<String>,
    pub sender_pubkey: String,
    pub wrapped_key: String,
    pub nonce: String,
    pub ciphertext: String,
    /// 是否同时触发 ntfy 提醒（例如对方离线）
    pub notify_hint: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct AckMessagesRequest {
    pub msg_ids: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct InitBlobRequest {
    pub file_size: u64,
    pub sha256: Option<String>,
    pub target_device_ids: Vec<String>,
}

#[derive(Debug, Serialize)]
pub struct InitBlobResponse {
    pub blob_id: String,
    pub uploaded_size: u64,
    pub expire_at: i64,
    pub upload_url: String,
}

#[derive(Debug, Serialize)]
pub struct BlobStatusResponse {
    pub blob_id: String,
    pub file_size: u64,
    pub uploaded_size: u64,
    pub sha256: String,
    pub ref_count: i64,
    pub expire_at: i64,
}

#[derive(Debug, Deserialize)]
pub struct CreateWebhookRequest {
    pub name: String,
    /// "user" | "group" | "broadcast"
    pub target_type: String,
    pub target_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WebhookInfo {
    pub webhook_id: String,
    pub name: String,
    pub secret: String,
    pub target_type: String,
    pub target_id: String,
    pub enabled: bool,
    pub invoke_url: String,
    pub created_at: i64,
}

#[derive(Debug, Deserialize)]
pub struct IncomingWebhookJson {
    pub title: Option<String>,
    pub message: Option<String>,
    pub text: Option<String>,
    pub level: Option<String>,
    pub url: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct ServerInfoResponse {
    pub name: String,
    pub version: String,
    pub public_url: String,
    pub relay_url: String,
    pub ntfy_enabled: bool,
    pub ntfy_public_url: String,
    pub max_blob_size_mb: u64,
    pub expire_days: i64,
}

#[derive(Debug, Serialize)]
pub struct ErrorResponse {
    pub error: String,
}

#[derive(Debug, Deserialize)]
pub struct UpdateGroupRequest {
    pub name: Option<String>,
    pub member_user_ids: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
pub struct UpdateEndpointRequest {
    pub iroh_endpoint_id: String,
}

// ============================== 管理后台 ==============================

#[derive(Debug, Serialize)]
pub struct AdminStats {
    pub users: i64,
    pub devices: i64,
    pub groups: i64,
    pub offline_messages: i64,
    pub offline_blobs: i64,
    pub blob_disk_bytes: i64,
    pub invites: i64,
    pub webhooks: i64,
}

#[derive(Debug, Serialize)]
pub struct AdminUserRow {
    pub user_id: String,
    pub username: String,
    pub created_at: i64,
    pub disabled: bool,
    pub must_change_password: bool,
    pub device_count: i64,
    pub message_count: i64,
    pub avatar_version: i64,
    /// 管理员已重置密码且用户尚未改密：管理页显示「临时密码」按钮
    pub has_temp_password: bool,
}

#[derive(Debug, Serialize)]
pub struct AdminDeviceRow {
    pub device_id: String,
    pub user_id: String,
    pub username: String,
    pub device_name: String,
    pub platform: String,
    pub last_seen_at: i64,
    pub disabled: bool,
    pub pending_messages: i64,
    pub avatar_version: i64,
}

#[derive(Debug, Deserialize, Default)]
pub struct MessageListQuery {
    pub device_id: Option<String>,
    pub user_id: Option<String>,
    pub limit: Option<i64>,
}

#[derive(Debug, Serialize)]
pub struct AdminMessageRow {
    pub msg_id: String,
    pub to_device_id: String,
    pub from_user_id: String,
    pub to_user_id: Option<String>,
    pub group_id: Option<String>,
    pub msg_type: String,
    pub created_at: i64,
    pub expire_at: i64,
}

#[derive(Debug, Deserialize)]
pub struct UpdateDeviceDisabledRequest {
    pub disabled: bool,
}

#[derive(Debug, Serialize)]
pub struct AdminSettings {
    pub allow_registration: bool,
    pub retention_days: i64,
}

#[derive(Debug, Deserialize)]
pub struct UpdateSettingsRequest {
    pub allow_registration: Option<bool>,
    pub retention_days: Option<i64>,
}
