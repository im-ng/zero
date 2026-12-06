pub const std = @import("std");
pub const constants = @import("constants.zig");

// Comptime feature flags, emitted by `build.zig` (-Dkafka / -Dduckdb). Lets a
// build drop a subsystem (and its native library) entirely.
pub const build_options = @import("build_options");

// zero dependencies
pub const zul = @import("zul");
pub const pgz = @import("pg");
pub const httpz = @import("httpz");
// pub const metriks = @import("metricz");
pub const rediz = @import("rediz");
pub const dotenv = @import("dotenv");
pub const zdt = @import("zdt");
pub const regexp = @import("regexp");
pub const mqttz = @import("mqttz");
pub const jwt = @import("jwt");
pub const natslib = @import("nats");

// GraphQL parser (graphql-zig) + zero's executor engine (src/graphql.zig).
pub const graphql = @import("graphql");
pub const gql = @import("graphql.zig");

// C declarations are generated at build time (translate-c Translator) and
// exposed directly at the module root, C names unwrapped.
pub const rdkafka = if (build_options.kafka) @import("cimport") else struct {};
pub const sqlitez = @import("sqlite");

pub const protobuf = @import("protobuf");

// Cross-platform system-info (zf). Powers the zsutil cpu/host/memory wrappers
// so examples like zero-stream run on macOS without reading /proc.
pub const sysinfo = @import("zf");

// zero internals
pub const logger = @import("logger.zig");
pub const config = @import("config.zig");
pub const metricz = @import("metricz.zig");
pub const container = @import("containers/container.zig");
pub const vault = @import("vault.zig");
pub const context = @import("context.zig");
pub const Context = @import("context.zig").Context;
pub const wsclient = @import("wsclient.zig");
pub const WebSocketClient = @import("wsclient.zig").Client;
pub const utils = @import("utils.zig");
pub const metriczServer = @import("metriczServer.zig");
pub const httpServer = @import("httpServer.zig");
pub const handler = @import("handler.zig");
pub const responder = @import("responder.zig");
pub const tracz = @import("mw/tracz.zig");
pub const baggage = @import("mw/baggage.zig");
pub const otel = @import("otel.zig");
pub const outbox = @import("outbox.zig");
pub const rateLimiter = @import("mw/rateLimiter.zig");
pub const kvstore = @import("kvstore/interface.zig");
pub const KVStore = kvstore.KVStore;
pub const filestore = @import("filestore/interface.zig");
pub const FileStore = filestore.FileStore;
pub const UploadedFile = filestore.UploadedFile;

pub const autocrud = @import("autocrud.zig");
pub const AutoCrudOptions = autocrud.AutoCrudOptions;
pub const addRestHandlers = autocrud.addRestHandlers;

pub const authz = @import("mw/authz.zig");
pub const AuthProvider = @import("mw/authProvider.zig");
pub const jwtClaims = AuthProvider.jwtClaims;
pub const rbac = @import("mw/rbac.zig");

pub const rdz = @import("datasource/rdz.zig");
pub const SQL = @import("datasource/sql/SQL.zig");

pub const SQLite = @import("datasource/sql/sqlite.zig");

pub const DuckDB = if (build_options.duckdb) @import("datasource/sql/duckdb.zig").DuckDB else struct {};
pub const DuckGres = @import("datasource/sql/duckgres.zig").DuckGres;
pub const ClickHouse = @import("datasource/sql/clickhouse.zig").ClickHouse;
pub const MySQL = @import("datasource/sql/mysql.zig").MySQL;
pub const datasourceInterface = @import("datasource/sql/interface.zig");
pub const Datasource = datasourceInterface.Interface;

pub const migration = @import("migration/migration.zig");
pub const migrate = @import("migration/migrate.zig");

// Specialized datasources (time-series / search)
pub const timeseriesInterface = @import("datasource/timeseries/timeseriesInterface.zig");
pub const Timeseries = timeseriesInterface.Timeseries;
pub const InfluxDB = @import("datasource/timeseries/influxdb.zig").InfluxDB;
pub const OpenTSDB = @import("datasource/timeseries/opentsdb.zig").OpenTSDB;

pub const searchInterface = @import("datasource/search/searchInterface.zig");
pub const Search = searchInterface.Search;
pub const Solr = @import("datasource/search/solr.zig").Solr;
pub const Meili = @import("datasource/search/meili.zig").Meili;
pub const meiliClient = @import("datasource/search/meiliClient.zig");

pub const graphInterface = @import("datasource/graph/graphInterface.zig");
pub const Graph = graphInterface.Graph;
pub const Dgraph = @import("datasource/graph/dgraph.zig").Dgraph;
pub const dgraphClient = @import("datasource/graph/dgraphClient.zig");

// NoSQL datasource (document / wide-column)
pub const nosqlInterface = @import("datasource/nosql/nosqlInterface.zig");
pub const NoSQL = nosqlInterface.NoSQL;
pub const Cassandra = @import("datasource/nosql/cassandra.zig").Cassandra;
pub const Couchbase = @import("datasource/nosql/couchbase.zig").Couchbase;
pub const MongoDB = @import("datasource/nosql/mongodb.zig").MongoDB;
pub const ArangoDB = @import("datasource/nosql/arangodb.zig").ArangoDB;

pub const client = @import("service/client.zig");
pub const circuit_breaker = @import("service/circuitBreaker.zig");
pub const Error = @import("http/errors.zig");

pub const scheduler = @import("cronz/scheduler.zig");
pub const cronz = @import("cronz/cronz.zig");
pub const cronJob = @import("cronz/job.zig");
pub const tick = @import("cronz/tick.zig");

pub const mqConfig = @import("pubsub/mqtt/config.zig");
pub const mqSubscriber = @import("pubsub/mqtt/subscriber.zig");
pub const mqMessage = @import("pubsub/mqtt/message.zig");
pub const MQTT = @import("pubsub/mqtt/MQTT.zig");

pub const kafka = if (build_options.kafka) @import("pubsub/kafka/kafka.zig") else struct {};
pub const kafkaSubscriber = if (build_options.kafka) @import("pubsub/kafka/subscriber.zig") else struct {};
pub const kafkaMessage = if (build_options.kafka) @import("pubsub/kafka/message.zig").Message else struct {};

pub const natsConfig = @import("pubsub/nats/config.zig").natsConfig;
pub const natsSubscriber = @import("pubsub/nats/subscriber.zig").natsSubscriber;
pub const natsMessage = @import("pubsub/nats/message.zig").natsMessage;
pub const nats = @import("pubsub/nats/NATS.zig").NATS;

pub const redisMessage = @import("pubsub/redis/message.zig").redisMessage;
pub const redisPubSub = @import("pubsub/redis/Redis.zig").Redis;

pub const sqsMessage = @import("pubsub/sqs/sqs.zig").Message;
pub const sqs = @import("pubsub/sqs/sqs.zig").SQS;
pub const gcpMessage = @import("pubsub/gcp/gcppubsub.zig").Message;
pub const gcpPubSub = @import("pubsub/gcp/gcppubsub.zig").GCP;
pub const gcp_oauth = @import("utils/oauth.zig");

pub const pubsubInterface = @import("pubsub/interface.zig");
pub const PubSub = pubsubInterface.Interface;

pub const WSHandler = @import("websocket.zig");
pub const WSMiddleware = @import("mw/ws.zig");
pub const WSClient = httpz.websocket.Conn;

/// System OpenSSL-backed TLS layer (see `src/tls/openssl.zig`). Used by the
/// MongoDB/Cassandra datasources, which wrap the `std.Io` reader/writer
/// interfaces it produces over the system OpenSSL library.
pub const tlso = @import("tls/openssl.zig");

// swagger files
pub const favIcon = @embedFile("static/favicon.ico");
pub const indexCss = @embedFile("static/index.css");
pub const indexHtml = @embedFile("static/index.html");
pub const oauthRedirect = @embedFile("static/oauth2-redirect.html");
pub const oauthRedirectJs = @embedFile("static/oauth2-redirect.js");
pub const swaggerInitializerJs = @embedFile("static/swagger-initializer.js");
pub const swaggerUIBundle = @embedFile("static/swagger-ui-bundle.js");
pub const swaggerUIBundlerPreset = @embedFile("static/swagger-ui-standalone-preset.js");
pub const swaggerUICss = @embedFile("static/swagger-ui.css");
pub const swaggerUIJs = @embedFile("static/swagger-ui.js");

pub const memory = @import("zsutil/memory.zig");
pub const cpu = @import("zsutil/cpu.zig");
pub const process = @import("zsutil/process.zig");
pub const host = @import("zsutil/host.zig");

pub const App = @import("app.zig");

pub const std_options: std.Options = .{
    .logFn = logger.custom,
};

pub fn main(init: std.process.Init) !void {
    utils.setIo(init.io);
    return @import("cli.zig").run(init.minimal.args, utils.io);
}
