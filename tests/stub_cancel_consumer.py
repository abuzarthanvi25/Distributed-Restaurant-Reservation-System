"""Stand-in for the Erlang worker: handles `cancel` commands until the real worker is ready.

It consumes the restaurant command queues, calls the MySQL procedure cancel_booking and replies on the
message's reply_to queue with the message's correlation_id, as described in messaging/contract.json.

    source .env   # or export the two passwords below
    .venv/bin/python tests/stub_cancel_consumer.py

Environment:
    GATHERSEAT_AMQP_PASSWORD   RabbitMQ password (required)
    GATHERSEAT_DB_PASSWORD     MySQL password (required)
    STUB_RESTAURANTS           comma separated restaurant ids to serve (default 1,2)
    STUB_DELAY                 seconds to wait before processing each command (default 0)
    STUB_MODE                  normal (default) | silent
                               silent = do the work and ack, but never reply (simulates a worker
                               that crashes after commit, so the web app sees an unknown outcome)

Reply codes: CANCELLED, ALREADY_CANCELLED, REJECTED (business error), UNSUPPORTED (other operations).
If MySQL is unreachable the command is NOT acknowledged and is requeued, so it is retried.
"""

import json
import os
import sys
import time

import mysql.connector
import pika

COMMAND_QUEUE = "gatherseat.restaurant.{}"
MYSQL_SIGNAL_ERRNO = 1644  # SQLSTATE 45000, raised by SIGNAL in the stored procedures


def env(name, default=None):
    value = os.getenv(name, default)
    if value is None:
        sys.exit(f"{name} is not set")
    return value


def connect_db():
    return mysql.connector.connect(
        host="127.0.0.1",
        port=3307,
        user="gatherseat",
        password=env("GATHERSEAT_DB_PASSWORD"),
        database="gatherseat",
        connection_timeout=3,
    )


def cancel_booking(reservation_id, customer_id):
    """Calls the procedure. Returns 'CANCELLED' or 'ALREADY_CANCELLED'."""
    conn = connect_db()
    try:
        cursor = conn.cursor()
        cursor.callproc("cancel_booking", (reservation_id, customer_id))
        for result in cursor.stored_results():
            row = result.fetchone()
            if row:
                return row[0]
        raise RuntimeError("cancel_booking returned no result")
    finally:
        conn.close()


def reply(channel, properties, body):
    if not properties.reply_to:
        return
    channel.basic_publish(
        exchange="",
        routing_key=properties.reply_to,
        properties=pika.BasicProperties(
            correlation_id=properties.correlation_id,
            content_type="application/json",
        ),
        body=json.dumps(body).encode("utf-8"),
    )


def make_handler(mode, delay):
    def handle(channel, method, properties, body):
        time.sleep(delay)
        request_id = properties.correlation_id
        reservation_id = None
        try:
            command = json.loads(body)
            request_id = command.get("request_id", request_id)
            reservation_id = command.get("reservation_id")
            operation = command.get("operation")

            if operation != "cancel":
                outcome = {"request_id": request_id, "code": "UNSUPPORTED",
                           "message": f"operation '{operation}' is not handled by this stub"}
            elif not isinstance(reservation_id, int) or not isinstance(command.get("actor_id"), int):
                outcome = {"request_id": request_id, "code": "REJECTED",
                           "reservation_id": reservation_id, "message": "Invalid cancellation parameters"}
            else:
                code = cancel_booking(reservation_id, command["actor_id"])
                outcome = {"request_id": request_id, "code": code, "reservation_id": reservation_id}
                print(f"[stub] {request_id}: {code}")
        except (json.JSONDecodeError, UnicodeDecodeError):
            outcome = {"request_id": request_id, "code": "REJECTED", "message": "Malformed command"}
        except mysql.connector.Error as error:
            if error.errno == MYSQL_SIGNAL_ERRNO:
                outcome = {"request_id": request_id, "code": "REJECTED",
                           "reservation_id": reservation_id, "message": error.msg}
                print(f"[stub] {request_id}: REJECTED ({error.msg})")
            else:
                # Database trouble: do not reply, do not ack. The command is retried.
                print(f"[stub] {request_id}: database error, requeueing: {error}")
                time.sleep(1)
                channel.basic_nack(method.delivery_tag, requeue=True)
                return

        if mode == "silent":
            print(f"[stub] {request_id}: processed, reply suppressed (silent mode)")
        else:
            reply(channel, properties, outcome)
        channel.basic_ack(method.delivery_tag)

    return handle


def main():
    restaurants = [int(r) for r in env("STUB_RESTAURANTS", "1,2").split(",")]
    mode = env("STUB_MODE", "normal")
    delay = float(env("STUB_DELAY", "0"))

    credentials = pika.PlainCredentials("gatherseat", env("GATHERSEAT_AMQP_PASSWORD"))
    connection = pika.BlockingConnection(pika.ConnectionParameters(
        host="127.0.0.1", port=5672, credentials=credentials, heartbeat=30))
    channel = connection.channel()
    channel.basic_qos(prefetch_count=1)

    handler = make_handler(mode, delay)
    for restaurant_id in restaurants:
        channel.basic_consume(queue=COMMAND_QUEUE.format(restaurant_id), on_message_callback=handler)

    print(f"[stub] serving restaurants {restaurants}, mode={mode}, delay={delay}s. Ctrl+C to stop.")
    try:
        channel.start_consuming()
    except KeyboardInterrupt:
        print("[stub] stopping")
    finally:
        connection.close()


if __name__ == "__main__":
    main()
