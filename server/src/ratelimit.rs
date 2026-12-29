//! 内存令牌桶限速（登录/注册/管理登录防爆破，个人规模够用；重启即清零）。
use std::collections::HashMap;
use std::sync::Mutex;

use chrono::Utc;

pub struct RateLimiter {
    buckets: Mutex<HashMap<String, (u32, i64)>>,
}

impl RateLimiter {
    pub fn new() -> Self {
        Self {
            buckets: Mutex::new(HashMap::new()),
        }
    }

    /// 窗口内第 limit 次以后拒绝；返回 true 表示放行。
    pub fn check(&self, key: &str, limit: u32, window_secs: i64) -> bool {
        let now = Utc::now().timestamp();
        let mut map = self.buckets.lock().unwrap();
        // 顺手清理早已过期的桶，防止无界增长
        map.retain(|_, v| now - v.1 < window_secs * 4);
        let entry = map
            .entry(key.to_string())
            .or_insert_with(|| (0u32, now));
        if now - entry.1 >= window_secs {
            *entry = (0u32, now);
        }
        if entry.0 >= limit {
            false
        } else {
            entry.0 += 1;
            true
        }
    }
}
