use crate::config::AppConfig;

pub async fn push_ntfy(
    client: &reqwest::Client,
    cfg: &AppConfig,
    topic: &str,
    title: &str,
    body: &str,
    click_url: Option<&str>,
    priority: Option<&str>,
) {
    if !cfg.ntfy_enabled || topic.trim().is_empty() {
        return;
    }

    let url = format!("{}/{}", cfg.ntfy_internal_url, topic.trim());
    let mut req = client
        .post(&url)
        .header("Title", sanitize_header(title))
        .header("Priority", priority.unwrap_or("default"))
        .header("Tags", "speech_balloon")
        .body(body.to_string());

    if let Some(token) = &cfg.ntfy_token {
        req = req.bearer_auth(token);
    }
    if let Some(click) = click_url {
        if !click.is_empty() {
            req = req.header("Click", sanitize_header(click));
        }
    }

    match req.send().await {
        Ok(resp) if resp.status().is_success() => {
            tracing::debug!("ntfy 推送成功 -> {}", topic);
        }
        Ok(resp) => {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            tracing::warn!("ntfy 推送失败 ({}): {}", status, text);
        }
        Err(e) => {
            tracing::warn!("ntfy 请求异常 -> {}: {}", url, e);
        }
    }
}

fn sanitize_header(input: &str) -> String {
    input
        .chars()
        .filter(|c| *c != '\r' && *c != '\n')
        .take(120)
        .collect()
}
