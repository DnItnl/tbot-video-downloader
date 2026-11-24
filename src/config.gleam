import envoy
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Config {
  Config(
    telegram_token: String,
    reply_timeout_ms: Int,
    health_port: Option(Int),
    worker: WorkerConfig,
    janitor: JanitorConfig,
  )
}

pub type WorkerConfig {
  WorkerConfig(
    download_dir: String,
    max_active: Int,
    max_queue: Int,
    download_timeout_seconds: Int,
    max_filesize: String,
  )
}

pub type JanitorConfig {
  JanitorConfig(download_dir: String, file_ttl_minutes: Int)
}

pub type ConfigError {
  MissingVariable(name: String)
  InvalidPositiveInteger(name: String)
  InvalidHealthPort
}

pub fn load() -> Result(Config, ConfigError) {
  parse(envoy.get)
}

pub fn parse(
  get: fn(String) -> Result(String, Nil),
) -> Result(Config, ConfigError) {
  use token <- result.try(require_env(get, "TELEGRAM_BOT_TOKEN"))
  use max_active <- result.try(positive_int(get, "MAX_ACTIVE_DOWNLOADS", 3))
  use max_queue <- result.try(positive_int(get, "MAX_QUEUE", 20))
  use download_timeout_seconds <- result.try(positive_int(
    get,
    "DOWNLOAD_TIMEOUT_SECONDS",
    120,
  ))
  use reply_timeout_ms <- result.try(positive_int(
    get,
    "REPLY_TIMEOUT_MS",
    300_000,
  ))
  use file_ttl_minutes <- result.try(positive_int(get, "FILE_TTL_MINUTES", 30))
  use health_port <- result.try(parse_health_port(get("HEALTH_PORT")))

  let download_dir = value_or_default(get, "DOWNLOAD_DIR", "downloads")
  Ok(Config(
    telegram_token: token,
    reply_timeout_ms:,
    health_port:,
    worker: WorkerConfig(
      download_dir:,
      max_active:,
      max_queue:,
      download_timeout_seconds:,
      max_filesize: value_or_default(get, "MAX_FILESIZE", "50M"),
    ),
    janitor: JanitorConfig(download_dir:, file_ttl_minutes:),
  ))
}

pub fn error_text(error: ConfigError) -> String {
  case error {
    MissingVariable(name) -> "Missing environment variable: " <> name
    InvalidPositiveInteger(name) -> name <> " must be a positive integer"
    InvalidHealthPort -> "HEALTH_PORT must be an integer between 1 and 65535"
  }
}

fn parse_health_port(
  value: Result(String, Nil),
) -> Result(Option(Int), ConfigError) {
  case value {
    Ok("") | Error(_) -> Ok(None)
    Ok(value) ->
      case int.parse(value) {
        Ok(port) if port >= 1 && port <= 65_535 -> Ok(Some(port))
        _ -> Error(InvalidHealthPort)
      }
  }
}

fn require_env(
  get: fn(String) -> Result(String, Nil),
  name: String,
) -> Result(String, ConfigError) {
  case get(name) |> result.map(string.trim) {
    Ok("") | Error(_) -> Error(MissingVariable(name))
    Ok(value) -> Ok(value)
  }
}

fn positive_int(
  get: fn(String) -> Result(String, Nil),
  name: String,
  default: Int,
) -> Result(Int, ConfigError) {
  case get(name) {
    Ok("") | Error(_) -> Ok(default)
    Ok(value) ->
      case int.parse(value) {
        Ok(number) if number > 0 -> Ok(number)
        _ -> Error(InvalidPositiveInteger(name))
      }
  }
}

fn value_or_default(
  get: fn(String) -> Result(String, Nil),
  name: String,
  default: String,
) -> String {
  case get(name) {
    Ok("") | Error(_) -> default
    Ok(value) -> value
  }
}
