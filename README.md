---
title: Telegram Video Downloader
emoji: 🎬
colorFrom: blue
colorTo: indigo
sdk: docker
app_port: 7860
---

# video_downloader

Telegram-бот скачивает видео по ссылке через `yt-dlp` и отправляет его как видео. Отправьте `/start`, `/help` или одну HTTP(S)-ссылку отдельным сообщением. Очередь хранится в памяти, у каждого пользователя может быть один запрос в очереди, на скачивании или на отправке.

## Hugging Face Spaces

1. Создайте Space с SDK **Docker** и загрузите файлы проекта. Метаданные Space уже заданы в начале этого README.
2. Добавьте `TELEGRAM_BOT_TOKEN` в **Settings → Variables and secrets → New secret**. Остальные настройки при необходимости задайте как Variables. Локальный `.env` храните вне репозитория.
3. Остановите другие экземпляры бота с этим токеном. Контейнер запускает один long-polling процесс и слушает HTTP на порту `7860`. Маршрут `/healthz` проверяет доступность процесса, а скачивание и ответы идут через Telegram.

Long polling использует исходящий HTTPS. Когда Space засыпает, бот перестаёт получать обновления, а сообщения в Telegram не будят контейнер. Для непрерывной работы выберите конфигурацию Space без автоматического сна. Очередь и временные загрузки подходят для эфемерного диска. [Docker Spaces](https://huggingface.co/docs/hub/spaces-sdks-docker), [режим сна](https://huggingface.co/docs/hub/spaces-gpus#sleep-time).

## Запуск на NixOS

Добавьте `TELEGRAM_BOT_TOKEN` в свой `.env`. Если файла ещё нет, используйте `.env.example` как шаблон.

```sh
direnv allow
gleam run
```

Без direnv переменные нужно экспортировать до запуска. Без Nix установите Gleam, Erlang/OTP, Rebar3, `yt-dlp`, `ffmpeg`, GNU `timeout` и GNU `find`.

## Контейнер

```sh
podman-compose up --build -d
```

Для Docker используйте `docker compose up --build -d`. Compose читает `.env` и хранит загрузки в именованном томе по пути `/app/downloads`. Запускайте один экземпляр long polling на токен.

## Настройки

| Переменная | По умолчанию | Назначение |
| --- | --- | --- |
| `TELEGRAM_BOT_TOKEN` | Обязательная | Токен бота |
| `DOWNLOAD_DIR` | `downloads` | Рабочий каталог загрузок |
| `MAX_ACTIVE_DOWNLOADS` | `3` | Число параллельных загрузок |
| `MAX_QUEUE` | `20` | Число запросов в очереди |
| `DOWNLOAD_TIMEOUT_SECONDS` | `120` | Тайм-аут одного процесса загрузки |
| `MAX_FILESIZE` | `50M` | Ограничение размера для `yt-dlp` |
| `REPLY_TIMEOUT_MS` | `300000` | Время ожидания загрузки с учётом очереди |
| `FILE_TTL_MINUTES` | `30` | Срок хранения файлов, оставшихся после сбоя |
| `HEALTH_PORT` | `7860` в контейнере | Порт HTTP-проверки. При локальном запуске пустое значение отключает сервер |

Перед отправкой бот отдельно проверяет лимит Telegram в 50 MB. По завершении он удаляет рабочий каталог задания вместе с временными файлами. При SIGTERM бот прекращает polling и даёт фоновым задачам ограниченное время на завершение. Уборщик подбирает оставшиеся файлы после перезапуска.

Перед публичным запуском нужна проверка доменов и перенаправлений для пользовательских ссылок.

## Проверки

```sh
gleam build
gleam format --check src test
gleam test
docker compose config --quiet
```
