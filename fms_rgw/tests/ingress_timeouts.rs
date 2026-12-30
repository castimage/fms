mod common;

use common::{
    client_roots, make_jwt, spawn_serve_with_shutdown, test_config, wait_ready_plain,
    wait_ready_tls, write_test_cert,
};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::watch;

/// 慢速请求头在配置时限内被关闭，不进入路由处理
#[tokio::test]
async fn slow_http1_headers_are_closed_within_limit() {
    let mut cfg = test_config();
    cfg.server.header_read_timeout_secs = 1;
    let (shutdown_tx, shutdown_rx) = watch::channel(());
    let (port, handle) = spawn_serve_with_shutdown(cfg, Some(shutdown_rx)).await;
    wait_ready_plain(port).await;

    let mut stream = TcpStream::connect(("127.0.0.1", port))
        .await
        .expect("连接测试网关失败");
    stream
        .write_all(b"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n")
        .await
        .expect("发送半截请求头失败");
    let started = Instant::now();
    let mut buf = [0u8; 128];
    let n = tokio::time::timeout(Duration::from_secs(4), stream.read(&mut buf))
        .await
        .expect("未完成请求头的连接应在 4s 内关闭")
        .expect("读取关闭结果失败");
    assert_eq!(n, 0, "未完成请求头应直接关闭连接");
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "应遵守 1s 请求头超时，实际耗时 {:?}",
        started.elapsed()
    );

    drop(stream);
    shutdown_tx.send(()).expect("发送关闭信号");
    tokio::time::timeout(Duration::from_secs(5), handle)
        .await
        .expect("服务应在 5s 内退出")
        .expect("服务任务不应 panic")
        .expect("服务应正常退出");
}

/// 请求体持续不结束时，中间件在配置时限后返回 408，不缓冲至无界等待
#[tokio::test]
async fn slow_request_body_returns_request_timeout() {
    let mut cfg = test_config();
    cfg.server.body_read_timeout_secs = 1;
    let (shutdown_tx, shutdown_rx) = watch::channel(());
    let (port, handle) = spawn_serve_with_shutdown(cfg, Some(shutdown_rx)).await;
    wait_ready_plain(port).await;

    let jwt = make_jwt(
        "00000000-0000-7000-0000-000000000001",
        "operator",
        3600,
        b"test-jwt-secret",
    );
    let partial = format!(
        "POST /api/gl/vouchers HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {jwt}\r\nContent-Type: application/json\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{{"
    );
    let mut stream = TcpStream::connect(("127.0.0.1", port))
        .await
        .expect("连接测试网关失败");
    stream
        .write_all(partial.as_bytes())
        .await
        .expect("发送半截请求体失败");

    let started = Instant::now();
    let mut response = Vec::new();
    let mut tmp = [0u8; 1024];
    loop {
        let remain = Duration::from_secs(4).saturating_sub(started.elapsed());
        assert!(!remain.is_zero(), "请求体读取超时后未返回响应");
        match tokio::time::timeout(remain, stream.read(&mut tmp)).await {
            Ok(Ok(0)) => break,
            Ok(Ok(n)) => response.extend_from_slice(&tmp[..n]),
            Ok(Err(e)) => panic!("读取超时响应失败：{e}"),
            Err(_) => continue,
        }
    }
    let text = String::from_utf8_lossy(&response);
    assert!(
        text.starts_with("HTTP/1.1 408 Request Timeout"),
        "应返回 408，实际响应：{text}"
    );
    assert!(text.contains("\"code\":40800"), "错误码应为 40800");
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "应遵守 1s 请求体超时，实际耗时 {:?}",
        started.elapsed()
    );

    drop(stream);
    shutdown_tx.send(()).expect("发送关闭信号");
    tokio::time::timeout(Duration::from_secs(5), handle)
        .await
        .expect("服务应在 5s 内退出")
        .expect("服务任务不应 panic")
        .expect("服务应正常退出");
}

/// 完成 TCP 连接但不发起 TLS 握手的客户端，在配置时限后被关闭并释放许可
#[tokio::test]
async fn silent_tls_client_is_closed_within_handshake_timeout() {
    let dir = std::env::temp_dir().join(format!(
        "fms-rgw-tls-timeout-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("系统时钟异常")
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).expect("创建证书临时目录失败");
    let (cert_path, key_path) = write_test_cert(&dir);
    let roots = client_roots(&cert_path);

    let mut cfg = test_config();
    cfg.tls.cert = Some(cert_path.display().to_string());
    cfg.tls.key = Some(key_path.display().to_string());
    cfg.tls.allow_insecure_fallback = false;
    cfg.server.tls_handshake_timeout_secs = 1;
    let (shutdown_tx, shutdown_rx) = watch::channel(());
    let (port, handle) = spawn_serve_with_shutdown(cfg, Some(shutdown_rx)).await;
    wait_ready_tls(port, &roots).await;

    let mut stream = TcpStream::connect(("127.0.0.1", port))
        .await
        .expect("连接 TLS 测试网关失败");
    let started = Instant::now();
    let mut buf = [0u8; 1];
    let n = tokio::time::timeout(Duration::from_secs(4), stream.read(&mut buf))
        .await
        .expect("静默 TLS 客户端应在 4s 内被关闭")
        .expect("读取关闭结果失败");
    assert_eq!(n, 0, "TLS 握手超时应关闭连接");
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "应遵守 1s TLS 握手超时，实际耗时 {:?}",
        started.elapsed()
    );

    drop(stream);
    shutdown_tx.send(()).expect("发送关闭信号");
    tokio::time::timeout(Duration::from_secs(5), handle)
        .await
        .expect("服务应在 5s 内退出")
        .expect("服务任务不应 panic")
        .expect("服务应正常退出");
    std::fs::remove_dir_all(&dir).expect("清理证书临时目录失败");
}
