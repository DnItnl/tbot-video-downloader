import gleam/bit_array
import gleam/crypto
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import simplifile
import telega/api
import telega/chat_action
import telega/client
import telega/context.{type Context}
import telega/error.{type TelegaError}
import telega/file
import telega/internal/multipart
import telega/model/types
import telega/reply
import telega/router.{type Router}
import telega/update
import tracker
import worker

pub type Dependencies {
  Dependencies(
    jobs: Subject(worker.Message),
    tracker: Subject(tracker.Message),
    reply_timeout_ms: Int,
  )
}

type BotContext =
  Context(Nil, TelegaError, Dependencies)

type DeliveryError {
  DownloadFailed(worker.Failure)
  FileTooLarge
  UploadFailed
}

const max_upload_bytes = 50_000_000

pub fn routes() -> Router(Nil, TelegaError, Dependencies) {
  router.new("video_downloader")
  |> router.on_command("start", fn(ctx, _) {
    reply.text(
      ctx,
      bilingual(
        "Hi! I download public videos from sites such as Pinterest, TikTok, Instagram, and Vimeo. Send one video link in a separate message.",
        "Привет! Я скачиваю общедоступные видео с Pinterest, TikTok, Instagram, Vimeo и других сайтов. Пришлите одну ссылку на видео отдельным сообщением.",
      ),
    )
  })
  |> router.fallback(handle_message)
  |> router.use_middleware(
    router.with_rate_limit(limit: 5, window_ms: 3000, on_limit: fn(ctx) {
      Ok(ctx)
    }),
  )
}

pub fn request_download(
  reply_timeout_ms: Int,
  jobs: Subject(worker.Message),
  url: String,
) -> Result(worker.DownloadFile, worker.Failure) {
  let id =
    crypto.strong_random_bytes(8)
    |> bit_array.base16_encode
    |> string.lowercase
  worker.request(jobs, id, url, reply_timeout_ms)
}

pub fn video_link(text: String) -> Result(String, Nil) {
  let text = string.trim(text)
  case
    uri.parse(text),
    list.any(string.to_graphemes(text), fn(c) { string.trim(c) == "" })
  {
    Ok(uri.Uri(scheme: Some(scheme), host: Some(host), userinfo: None, ..)),
      False
      if host != "" && { scheme == "http" || scheme == "https" }
    -> Ok(text)
    _, _ -> Error(Nil)
  }
}

fn handle_message(
  ctx: BotContext,
  incoming: update.Update,
) -> Result(BotContext, TelegaError) {
  case update.message(incoming) {
    None -> Ok(ctx)
    Some(message) -> {
      let text = option.or(message.text, message.caption) |> option.unwrap("")
      case video_link(text) {
        Ok(url) if incoming.from_id > 0 ->
          start_download(ctx, incoming.from_id, url)
        _ ->
          reply.text(
            ctx,
            bilingual(
              "Please send a single HTTP or HTTPS video link.",
              "Пожалуйста, пришлите одну HTTP- или HTTPS-ссылку на видео.",
            ),
          )
      }
    }
  }
}

fn start_download(
  ctx: BotContext,
  user_id: Int,
  url: String,
) -> Result(BotContext, TelegaError) {
  let jobs_tracker = ctx.dependencies.tracker
  case tracker.acquire(jobs_tracker, user_id) {
    Error(tracker.AlreadyActive) ->
      reply.text(
        ctx,
        bilingual(
          "Please wait for your previous video.",
          "Пожалуйста, дождитесь предыдущего видео.",
        ),
      )
    Error(tracker.Unavailable) -> reply.text(ctx, failure_text(worker.Unknown))
    Ok(lease) ->
      case
        reply.with_text(
          ctx,
          bilingual("Downloading your video…", "Скачиваю ваше видео…"),
        )
      {
        Error(error) -> {
          tracker.release(jobs_tracker, lease)
          Error(error)
        }
        Ok(status) -> {
          process.spawn_unlinked(fn() {
            let outcome =
              chat_action.with_action(ctx, chat_action.UploadVideo, fn() {
                deliver_download(ctx, url)
              })
            update_status(ctx, status.message_id, outcome)
            tracker.release(jobs_tracker, lease)
          })
          Ok(ctx)
        }
      }
  }
}

fn deliver_download(
  ctx: BotContext,
  url: String,
) -> Result(Nil, DeliveryError) {
  let deps = ctx.dependencies
  use download <- result.try(
    request_download(deps.reply_timeout_ms, deps.jobs, url)
    |> result.map_error(DownloadFailed),
  )
  let outcome = send_download(ctx, download.path)
  let _ = simplifile.delete(download.directory)
  outcome
}

fn send_download(ctx: BotContext, path: String) -> Result(Nil, DeliveryError) {
  use info <- result.try(
    simplifile.file_info(path) |> result.replace_error(UploadFailed),
  )
  case info.size > max_upload_bytes {
    True -> Error(FileTooLarge)
    False -> {
      use attachment <- result.try(
        file.from_file_with_name(path, "media")
        |> file.to_multipart_file
        |> result.replace_error(UploadFailed)
        |> result.try(option.to_result(_, UploadFailed)),
      )
      upload_video(ctx, attachment)
      |> result.map(fn(_) { Nil })
      |> result.replace_error(UploadFailed)
    }
  }
}

fn upload_video(
  ctx: BotContext,
  attachment: file.MultipartFile,
) -> Result(types.Message, TelegaError) {
  let business = update.business_connection_id(ctx.update)
  let thread = update.message_thread_id(ctx.update)
  let topic = update.direct_messages_topic_id(ctx.update)
  let chat_id = types.Int(ctx.update.chat_id)
  let reference = types.StringV("attach://" <> attachment.field_name)
  let parts =
    [
      Some(multipart.FieldPart("chat_id", int.to_string(ctx.update.chat_id))),
      option.map(business, multipart.FieldPart("business_connection_id", _)),
      option.map(thread, fn(id) {
        multipart.FieldPart("message_thread_id", int.to_string(id))
      }),
      option.map(topic, fn(id) {
        multipart.FieldPart("direct_messages_topic_id", int.to_string(id))
      }),
      Some(multipart.FieldPart("video", "attach://" <> attachment.field_name)),
      Some(multipart.FilePart(
        name: attachment.field_name,
        filename: attachment.filename,
        content_type: option.unwrap(
          attachment.mime_type,
          "application/octet-stream",
        ),
        content: attachment.content,
      )),
    ]
    |> list.filter_map(option.to_result(_, Nil))
  let boundary = multipart.new_boundary()
  let original = ctx.config.api_client
  // Telega v4's sendVideo method encodes JSON. Use its multipart transport for
  // this call while keeping the method's typed response and error decoding.
  let transport =
    client.set_fetch_client(original, fn(_) {
      client.fetch_multipart(
        original,
        method: "sendVideo",
        content_type: multipart.content_type_header(boundary),
        body: multipart.encode(boundary, parts),
      )
    })
    |> client.set_max_retry_attempts(0)

  api.send_video(
    transport,
    types.SendVideoParameters(
      chat_id:,
      business_connection_id: business,
      message_thread_id: thread,
      video: reference,
      duration: None,
      width: None,
      height: None,
      thumbnail: None,
      cover: None,
      start_timestamp: None,
      caption: None,
      parse_mode: None,
      caption_entities: None,
      show_caption_above_media: None,
      has_spoiler: None,
      supports_streaming: None,
      disable_notification: None,
      protect_content: None,
      allow_paid_broadcast: None,
      message_effect_id: None,
      reply_parameters: None,
      reply_markup: None,
      ephemeral_message_parameters: None,
      direct_messages_topic_id: topic,
      suggested_post_parameters: None,
    ),
  )
}

fn update_status(
  ctx: BotContext,
  message_id: Int,
  outcome: Result(Nil, DeliveryError),
) -> Nil {
  case outcome {
    Ok(_) -> {
      let _ =
        api.delete_message(
          ctx.config.api_client,
          types.DeleteMessageParameters(
            chat_id: types.Int(ctx.update.chat_id),
            message_id:,
          ),
        )
      Nil
    }
    Error(reason) -> {
      let text = case reason {
        DownloadFailed(failure) -> failure_text(failure)
        FileTooLarge ->
          bilingual(
            "This file exceeds Telegram’s 50 MB upload limit.",
            "Размер файла превышает лимит Telegram в 50 МБ.",
          )
        UploadFailed ->
          bilingual(
            "I couldn’t send the video. Please try again later.",
            "Не удалось отправить видео. Попробуйте позже.",
          )
      }
      case
        reply.edit_text(
          ctx,
          types.EditMessageTextParameters(
            business_connection_id: update.business_connection_id(ctx.update),
            chat_id: Some(types.Int(ctx.update.chat_id)),
            message_id: Some(message_id),
            text: Some(text),
            inline_message_id: None,
            parse_mode: None,
            entities: None,
            link_preview_options: None,
            reply_markup: None,
            rich_message: None,
          ),
        )
      {
        Ok(_) -> Nil
        Error(_) -> {
          let _ = reply.with_text(ctx, text)
          Nil
        }
      }
    }
  }
}

fn failure_text(failure: worker.Failure) -> String {
  case failure {
    worker.Busy ->
      bilingual(
        "The service is busy. Please try again in a minute.",
        "Сервис занят. Попробуйте через минуту.",
      )
    worker.TimedOut ->
      bilingual(
        "The download took too long. Please try again later.",
        "Скачивание заняло слишком много времени. Попробуйте позже.",
      )
    worker.Unsupported ->
      bilingual("This link is not supported.", "Эта ссылка не поддерживается.")
    worker.Unavailable ->
      bilingual(
        "This video is unavailable. It may be private or deleted.",
        "Видео недоступно. Возможно, оно закрыто для просмотра или удалено.",
      )
    worker.NoFile ->
      bilingual(
        "No video file was downloaded. It may exceed the size limit.",
        "Не удалось скачать видео. Возможно, его размер превышает лимит.",
      )
    worker.Unknown ->
      bilingual(
        "Something went wrong during the download. Please try again later.",
        "При скачивании произошла ошибка. Попробуйте позже.",
      )
  }
}

fn bilingual(english: String, russian: String) -> String {
  english <> "\n\n" <> russian
}
