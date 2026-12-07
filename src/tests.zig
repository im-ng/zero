const std = @import("std");

pub const zero = @import("zero.zig");
pub const constants = @import("constants.zig");
pub const utils = @import("utils.zig");
pub const responder = @import("responder.zig");
pub const errors = @import("http/errors.zig");
pub const job = @import("cronz/job.zig");
pub const config = @import("config.zig");
pub const memory = @import("zsutil/memory.zig");
pub const cpu = @import("zsutil/cpu.zig");
pub const process = @import("zsutil/process.zig");
pub const host = @import("zsutil/host.zig");
pub const cronz = @import("cronz/cronz.zig");
pub const scheduler = @import("cronz/scheduler.zig");
pub const tick = @import("cronz/tick.zig");
pub const authProvider = @import("mw/authProvider.zig");
pub const authz = @import("mw/authz.zig");
pub const tracz = @import("mw/tracz.zig");
pub const ws = @import("mw/ws.zig");
pub const rbac = @import("mw/rbac.zig");
pub const logger = @import("logger.zig");
pub const app = @import("app.zig");
pub const datasourceError = @import("datasource/sql/error.zig");
pub const migrate = @import("migration/migrate.zig");
pub const kafkaConfig = @import("pubsub/kafka/config.zig");
pub const kafkaSubscriber = @import("pubsub/kafka/subscriber.zig");
pub const mqttConfig = @import("pubsub/mqtt/config.zig");
pub const mqttSubscriber = @import("pubsub/mqtt/subscriber.zig");
pub const natsConfig = @import("pubsub/nats/config.zig");
pub const natsSubscriber = @import("pubsub/nats/subscriber.zig");
pub const pubsub = @import("pubsub/interface.zig");
pub const datasourceInterface = @import("datasource/sql/interface.zig");
pub const circuitBreaker = @import("service/circuitBreaker.zig");
pub const mongodbClient = @import("datasource/nosql/mongodbClient.zig");

comptime {
    _ = zero;
    _ = constants;
    _ = utils;
    _ = responder;
    _ = errors;
    _ = job;
    _ = config;
    _ = memory;
    _ = cpu;
    _ = process;
    _ = host;
    _ = cronz;
    _ = scheduler;
    _ = tick;
    _ = authProvider;
    _ = authz;
    _ = tracz;
    _ = ws;
    _ = rbac;
    _ = logger;
    _ = app;
    _ = datasourceError;
    _ = migrate;
    _ = kafkaConfig;
    _ = kafkaSubscriber;
    _ = mqttConfig;
    _ = mqttSubscriber;
    _ = natsConfig;
    _ = natsSubscriber;
    _ = pubsub;
    _ = datasourceInterface;
    _ = circuitBreaker;
    _ = mongodbClient;

    _ = @import("mw/baggage.zig");
    _ = @import("utils/sigv4.zig");

    // coverage breakers
    // _ = @import("service/client.zig");

    // test files split out of >500-line sources (see AGENTS.md test layout)
    _ = @import("containers/container_test.zig");
    _ = @import("context_test.zig");
    _ = @import("app_test.zig");
    _ = @import("service/client_test.zig");
    _ = @import("logger_test.zig");
    _ = @import("datasource/sql/interface_test.zig");

    // 0.5.5 API freeze gate: pins the public names of Context and App.
    _ = @import("api_freeze_test.zig");

    // FakeServer-backed tests for the search clients.
    _ = @import("datasource/fakeserver.zig");
    _ = @import("datasource/search/meili_test.zig");
    _ = @import("datasource/search/solr_test.zig");

    // Inline `test` blocks in these modules are not pulled into the test binary
    // by the transitive `zero` import alone: their `pub const` in `zero.zig`
    // is unreachable, so Zig lazily skips analyzing the file (and its tests).
    // Force analysis explicitly so `zig build test` actually runs them.
    _ = @import("autocrud.zig");
    _ = @import("graphql.zig");
    _ = @import("filestore/local.zig");
}
