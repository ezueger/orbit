//! Calls to the API server on behalf of the signed-in user.

use super::create_http_client_async_with_url_strict;
use hbb_common::{config::LocalConfig, timeout, ResultType};

fn access_token() -> String {
    LocalConfig::get_option("access_token")
}

pub fn is_signed_in() -> bool {
    !access_token().is_empty()
}

/// Returns the status and the body. The access token opens everything the user may open, so it
/// goes to an `https` API server with a valid certificate only, and never through the rendezvous
/// server, which other requests fall back to. `milliseconds` is how long it may take.
pub async fn post(path: &str, body: String, milliseconds: u64) -> ResultType<(u16, String)> {
    let api_server = crate::ui_interface::get_api_server();
    let url = format!("{}{path}", api_server.trim_end_matches('/'));
    let request = async {
        let response = create_http_client_async_with_url_strict(&url)
            .await?
            .post(&url)
            .bearer_auth(access_token())
            .header("Content-Type", "application/json")
            .body(body)
            .send()
            .await?;
        let status = response.status().as_u16();
        ResultType::Ok((status, response.text().await?))
    };
    timeout(milliseconds, request).await?
}
