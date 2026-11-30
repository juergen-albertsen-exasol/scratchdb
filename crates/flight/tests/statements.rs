//! flight-sql spec — Statement queries, Statement updates.

mod common;

use arrow_flight::sql::CommandStatementQuery;
use common::{Must, Server, assert_status, column, first_ticket, rows};
use tonic::Code;

fn statement(sql: &str) -> CommandStatementQuery {
    CommandStatementQuery {
        query: sql.to_string(),
        transaction_id: None,
    }
}

fn field_names(info: &arrow_flight::FlightInfo) -> Vec<String> {
    let schema = info.clone().try_decode_schema().must();
    schema.fields().iter().map(|f| f.name().clone()).collect()
}

// Scenario: Query
#[tokio::test]
async fn query() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let info = client
        .flight_info(statement(
            "SELECT id, name FROM (VALUES (1, 'alice'), (2, 'bob')) AS t(id, name) ORDER BY id",
        ))
        .await
        .must();
    assert_eq!(field_names(&info), ["id", "name"]);
    assert_eq!(info.endpoint.len(), 1);
    let batches = client.fetch(&info).await.must();
    assert_eq!(column(&batches, 0), ["1", "2"]);
    assert_eq!(column(&batches, 1), ["alice", "bob"]);
}

// Scenario: Empty result
#[tokio::test]
async fn empty_result() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let info = client
        .flight_info(statement("SELECT 1 AS a WHERE false"))
        .await
        .must();
    assert_eq!(field_names(&info), ["a"]);
    assert_eq!(rows(&client.fetch(&info).await.must()), 0);
}

// Scenario: DDL through a statement query
#[tokio::test]
async fn ddl_through_a_statement_query() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let info = client
        .flight_info(statement("CREATE TABLE q (id INTEGER)"))
        .await
        .must();
    assert!(field_names(&info).is_empty());
    // No DoGet for the CREATE TABLE: it has already taken effect.
    let batches = client.query("SELECT count(*) AS n FROM q").await.must();
    assert_eq!(column(&batches, 0), ["0"]);
}

// Scenario: Insert through a statement query
#[tokio::test]
async fn insert_through_a_statement_query() {
    let server = Server::start().await;
    let mut client = server.login().await;
    client.update("CREATE TABLE q (id INTEGER)").await.must();
    let info = client
        .flight_info(statement("INSERT INTO q VALUES (1), (2)"))
        .await
        .must();
    assert_eq!(field_names(&info), ["count"]);
    let batches = client.fetch(&info).await.must();
    assert_eq!(column(&batches, 0), ["2"]);
}

// Scenario: Ticket redeemed twice
#[tokio::test]
async fn ticket_redeemed_twice() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let info = client.flight_info(statement("SELECT 1 AS a")).await.must();
    let ticket = first_ticket(&info).must();
    let (batches, error) = client.do_get(ticket.clone()).await.must();
    assert!(error.is_none());
    assert_eq!(column(&batches, 0), ["1"]);
    assert_status(client.do_get(ticket).await, Code::NotFound, "");
}

// Scenario: Ticket of another session
#[tokio::test]
async fn ticket_of_another_session() {
    let server = Server::start().await;
    let mut a = server.login().await;
    let mut b = server.login().await;
    let info = a.flight_info(statement("SELECT 1 AS a")).await.must();
    let ticket = first_ticket(&info).must();
    assert_status(b.do_get(ticket).await, Code::NotFound, "");
}

// Scenario: Several statements
#[tokio::test]
async fn several_statements() {
    let server = Server::start().await;
    let mut client = server.login().await;
    assert_status(
        client.flight_info(statement("SELECT 1; SELECT 2")).await,
        Code::InvalidArgument,
        "Error [syntax]:",
    );
}

// Scenario: No statement
#[tokio::test]
async fn no_statement() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let result = client.flight_info(statement("  -- nothing")).await;
    match &result {
        Err(s) => assert!(
            s.message().starts_with("Error [syntax]:"),
            "{}",
            s.message()
        ),
        Ok(_) => panic!("accepted an empty statement"),
    }
    assert_status(result, Code::InvalidArgument, "");
}

// Scenario: Update counts
#[tokio::test]
async fn update_counts() {
    let server = Server::start().await;
    let mut client = server.login().await;
    let mut counts = Vec::new();
    for sql in [
        "CREATE TABLE u (id INTEGER)",
        "INSERT INTO u VALUES (1), (2), (3)",
        "CREATE TABLE u2 AS SELECT * FROM u WHERE id > 1",
        "DROP TABLE u2",
    ] {
        counts.push(client.update(sql).await.must());
    }
    assert_eq!(counts, [0, 3, 2, 0]);
}

// Scenario: Query as an update
#[tokio::test]
async fn query_as_an_update() {
    let server = Server::start().await;
    let mut client = server.login().await;
    assert_status(
        client.update("SELECT 1").await,
        Code::InvalidArgument,
        "returns rows",
    );
}
