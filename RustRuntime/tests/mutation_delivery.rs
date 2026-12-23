//! Mutation and action delivery against a loopback endpoint that speaks just enough of the
//! Convex sync protocol: queue order, pipelining, and retry identity across a dropped connection.

mod support;

use std::{sync::Arc, time::Duration};

use convex_runtime::{CancellationSignal, RuntimeClient, RuntimeError};
use futures::future::join_all;
use serde_json::json;
use support::{arguments, FakeDeployment, RequestKind, PROMPTLY};
use tokio::time::timeout;

const BACK_TO_BACK: usize = 50;

/// Queues the mutation `messages:send` once per index, one call right after another, then
/// waits for every result.
async fn send_back_to_back(
    client: Arc<RuntimeClient>,
    count: usize,
) -> Vec<Result<String, RuntimeError>> {
    let pending: Vec<_> = (0..count)
        .map(|index| {
            client
                .mutation(
                    "messages:send".to_owned(),
                    arguments(&[("index", &format!("\"{index}\""))]),
                )
                .expect("a valid mutation is queued")
        })
        .collect();
    join_all(
        pending
            .iter()
            .map(|mutation| mutation.result(Arc::new(CancellationSignal::new()))),
    )
    .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn mutations_reach_the_deployment_in_call_order_while_earlier_ones_are_unanswered() {
    let mut deployment = FakeDeployment::start().await;
    let client = Arc::new(RuntimeClient::new(deployment.url.clone(), None));
    let sends = tokio::spawn(send_back_to_back(Arc::clone(&client), BACK_TO_BACK));

    let mut connection = deployment.next_connection().await;
    let mut received = Vec::new();
    // Every mutation arrives before any is answered, so none waited for an earlier result.
    for _ in 0..BACK_TO_BACK {
        received.push(connection.next_request().await);
    }
    for request in &received {
        connection
            .answer(request, json!(request.argument("index")))
            .await;
    }
    let results = timeout(PROMPTLY, sends)
        .await
        .expect("every mutation completes once answered")
        .expect("sending task");

    let expected: Vec<String> = (0..BACK_TO_BACK).map(|index| index.to_string()).collect();
    let arrived: Vec<String> = received
        .iter()
        .map(|request| request.argument("index"))
        .collect();
    assert_eq!(arrived, expected, "mutations arrived out of call order");
    assert!(received
        .iter()
        .all(|request| request.kind == RequestKind::Mutation));
    let outputs: Vec<String> = results
        .into_iter()
        .map(|result| result.expect("mutation result"))
        .collect();
    let expected_outputs: Vec<String> = expected
        .iter()
        .map(|index| format!("\"{index}\""))
        .collect();
    assert_eq!(
        outputs, expected_outputs,
        "each caller receives its own result"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unanswered_mutation_is_resent_with_its_session_and_request_after_a_reconnect() {
    let mut deployment = FakeDeployment::start().await;
    let client = Arc::new(RuntimeClient::new(deployment.url.clone(), None));
    let send = tokio::spawn(send_back_to_back(Arc::clone(&client), 1));

    let mut first = deployment.next_connection().await;
    let original = first.next_request().await;
    let session = first.session_id.clone();
    // The connection drops before the deployment answers, as if the response were lost.
    drop(first);

    let mut second = deployment.next_connection().await;
    assert_eq!(
        second.session_id, session,
        "the reconnect started a new session"
    );
    let resent = second.next_request().await;
    assert_eq!(resent.kind, RequestKind::Mutation);
    assert_eq!(
        resent.request_id, original.request_id,
        "the retry has a new request ID"
    );
    assert_eq!(resent.arguments, original.arguments);
    second.answer(&resent, json!("committed")).await;

    let results = timeout(PROMPTLY, send)
        .await
        .expect("the resent mutation completes")
        .expect("sending task");
    assert_eq!(results.len(), 1);
    assert_eq!(results[0].as_deref().ok(), Some("\"committed\""));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_action_sent_before_the_connection_drops_fails_and_is_not_resent() {
    let mut deployment = FakeDeployment::start().await;
    let client = Arc::new(RuntimeClient::new(deployment.url.clone(), None));
    let action = tokio::spawn({
        let client = Arc::clone(&client);
        async move {
            client
                .action(
                    "notifications:deliver".to_owned(),
                    arguments(&[("index", "\"0\"")]),
                    Arc::new(CancellationSignal::new()),
                )
                .await
        }
    });

    let mut first = deployment.next_connection().await;
    assert_eq!(first.next_request().await.kind, RequestKind::Action);
    drop(first);

    let outcome = timeout(PROMPTLY, action)
        .await
        .expect("the in-flight action fails after the connection drops")
        .expect("action task");
    match outcome {
        Err(RuntimeError::Server { message }) => assert!(
            message.contains("Connection lost while action was in flight"),
            "{message}"
        ),
        other => panic!("expected the action to fail, got {other:?}"),
    }
    let mut second = deployment.next_connection().await;
    assert!(
        timeout(Duration::from_millis(500), second.next_request())
            .await
            .is_err(),
        "the action was resent after the reconnect"
    );
}
