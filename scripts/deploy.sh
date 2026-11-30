#!/usr/bin/env bash
set -euo pipefail

# Задаём постоянные пути и имя проекта Docker Compose.
base_dir="/opt/marketplace-cd"
releases_dir="$base_dir/releases"
runtime_env="$base_dir/shared/runtime.env"
current_link="$base_dir/current"
previous_link="$base_dir/previous"
lock_file="$base_dir/deploy.lock"
project_name="marketplace-cd"

# Проверяем единственный аргумент: SHA из 40 строчных шестнадцатеричных символов.
if [[ $# -ne 1 || ! "$1" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Использование: bash scripts/deploy.sh <SHA>" >&2
    exit 1
fi
sha="$1"

# Находим настоящий путь к скрипту и каталог релиза.
script_path="$(realpath -e -- "${BASH_SOURCE[0]}")"
script_dir="$(dirname -- "$script_path")"
release_dir="$(dirname -- "$script_dir")"
releases_dir="$(realpath -e -- "$releases_dir")"
release_name="$(basename -- "$release_dir")"

# Проверяем расположение и имя папки релиза.
# Предполагается, что RUN_ID и RUN_ATTEMPT состоят из цифр.
if [[ "$(dirname -- "$release_dir")" != "$releases_dir" ]] ||
   [[ ! "$release_name" =~ ^${sha}-[0-9]+-[0-9]+$ ]]; then
    echo "Неверное расположение или имя папки релиза: $release_dir" >&2
    exit 1
fi

# Получаем блокировку максимум на 600 секунд и держим дескриптор открытым.
exec {lock_fd}>"$lock_file"
if ! flock -w 600 "$lock_fd"; then
    echo "Не удалось получить блокировку деплоя за 600 секунд." >&2
    exit 1
fi

# Проверяем обязательные файлы нового релиза и общие настройки.
if [[ ! -r "$runtime_env" ||
      ! -r "$release_dir/compose.deploy.yml" ||
      ! -r "$release_dir/scripts/deploy_smoke.py" ||
      ! -f "$release_dir/services/order-service/Dockerfile" ]]; then
    echo "Не найден один из обязательных файлов релиза или runtime.env." >&2
    exit 1
fi

# Запоминаем текущий релиз до любых изменений.
old_release=""
if [[ -L "$current_link" ]]; then
    if ! old_release="$(realpath -e -- "$current_link")"; then
        echo "Ссылка current не указывает на существующий релиз." >&2
        exit 1
    fi
    if [[ "$(dirname -- "$old_release")" != "$releases_dir" ||
          ! -r "$old_release/.image" ||
          ! -r "$old_release/compose.deploy.yml" ||
          ! -r "$old_release/scripts/deploy_smoke.py" ]]; then
        echo "Текущий релиз непригоден для отката." >&2
        exit 1
    fi
    if [[ "$old_release" == "$release_dir" ]]; then
        echo "Нельзя повторно развернуть папку, на которую уже указывает current." >&2
        exit 1
    fi
elif [[ -e "$current_link" ]]; then
    echo "current существует, но не является символической ссылкой." >&2
    exit 1
fi

# Проверяем previous и запоминаем её исходное содержимое для аварийного восстановления.
previous_existed=false
previous_target=""
if [[ -L "$previous_link" ]]; then
    previous_existed=true
    previous_target="$(readlink -- "$previous_link")"
elif [[ -e "$previous_link" ]]; then
    echo "previous существует, но не является символической ссылкой." >&2
    exit 1
fi

# Вызываем Compose с файлом и образом указанного релиза.
compose_for_release() {
    local selected_release="$1"
    local image
    shift

    if [[ ! -r "$selected_release/.image" ]]; then
        echo "Не удалось прочитать $selected_release/.image" >&2
        return 1
    fi
    image="$(< "$selected_release/.image")"
    if [[ -z "$image" || "$image" == *$'\n'* ]]; then
        echo "В $selected_release/.image должно быть одно имя образа." >&2
        return 1
    fi

    ORDER_SERVICE_IMAGE="$image" docker compose \
        --project-name "$project_name" \
        --env-file "$runtime_env" \
        -f "$selected_release/compose.deploy.yml" \
        "$@"
}

# Восстанавливаем прежний сервис или останавливаем неудачный первый выпуск.
restore_previous_release() {
    if [[ -n "$old_release" ]]; then
        echo "Восстанавливаем предыдущий релиз: $old_release" >&2

        if compose_for_release "$old_release" config --quiet &&
           compose_for_release "$old_release" up \
               -d --no-build --wait --wait-timeout 180 order-service &&
           compose_for_release "$old_release" exec \
               -T order-service python - \
               < "$old_release/scripts/deploy_smoke.py"; then
            echo "Previous release restored"
            return 0
        fi

        echo "Rollback failed" >&2
        return 1
    fi

    echo "Это первый выпуск: откатить его пока некуда." >&2
    if ! compose_for_release "$release_dir" stop order-service; then
        echo "Не удалось остановить неудачный order-service." >&2
        return 1
    fi
}

# Собираем образ до изменения работающего контейнера.
image_name="marketplace-cd-order:$release_name"
docker build \
    --tag "$image_name" \
    --label "org.opencontainers.image.revision=$sha" \
    "$release_dir/services/order-service"

# Сохраняем имя образа и проверяем конфигурацию нового релиза.
printf '%s\n' "$image_name" > "$release_dir/.image"
compose_for_release "$release_dir" config --quiet

# Подготавливаем временные ссылки на той же файловой системе.
links_dir="$(mktemp -d "$base_dir/.deploy-links.XXXXXXXX")"
cleanup_links() {
    rm -f -- "$links_dir/current" "$links_dir/previous" \
        "$links_dir/previous-backup"
    rmdir -- "$links_dir" 2>/dev/null || true
}
trap cleanup_links EXIT

ln -s -- "$release_dir" "$links_dir/current"
if [[ -n "$old_release" ]]; then
    ln -s -- "$old_release" "$links_dir/previous"
    if [[ "$previous_existed" == true ]]; then
        ln -s -- "$previous_target" "$links_dir/previous-backup"
    fi
fi

# Запускаем новый сервис и передаём smoke-скрипт в Python внутри контейнера.
if compose_for_release "$release_dir" up \
       -d --no-build --wait --wait-timeout 180 order-service &&
   compose_for_release "$release_dir" exec \
       -T order-service python - \
       < "$release_dir/scripts/deploy_smoke.py"; then
    echo "Новый сервис запущен и прошёл smoke-проверку."
else
    echo "Запуск или smoke-проверка завершились ошибкой." >&2
    compose_for_release "$release_dir" logs --tail 100 order-service || \
        echo "Не удалось получить логи order-service." >&2

    restore_previous_release || true
    exit 1
fi

# Атомарно заменяем previous; при первом выпуске не создаём эту ссылку.
if [[ -n "$old_release" ]]; then
    if ! mv -Tf -- "$links_dir/previous" "$previous_link"; then
        echo "Не удалось обновить previous." >&2
        restore_previous_release || true
        exit 1
    fi
fi

# Атомарно заменяем current; при ошибке пытаемся восстановить previous.
if ! mv -Tf -- "$links_dir/current" "$current_link"; then
    echo "Не удалось обновить current." >&2

    if [[ -n "$old_release" ]]; then
        if [[ "$previous_existed" == true ]]; then
            mv -Tf -- "$links_dir/previous-backup" "$previous_link" || \
                echo "Не удалось восстановить ссылку previous." >&2
        else
            rm -f -- "$previous_link" || \
                echo "Не удалось удалить новую ссылку previous." >&2
        fi
    fi

    restore_previous_release || true
    exit 1
fi

# Сообщаем об успешном выпуске.
echo "Deploy OK $sha"
