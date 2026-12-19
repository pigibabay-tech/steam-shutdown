# Code signing policy

Бесплатная подпись кода для релизов `steam-shutdown.exe` предоставляется
[SignPath.io](https://about.signpath.io), сертификат — [SignPath Foundation](https://signpath.org).
Подписываются только сборки `steam-shutdown.exe`, автоматически собранные в
GitHub Actions из исходников этого репозитория (тег релиза).

Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by [SignPath Foundation](https://signpath.org).

## Статус

Заявка в SignPath Foundation ещё не подана: релиз v1.1.0 (2026-12-19) не подписан,
его подлинность проверяется по SHA-256 (см. [README.md](README.md), раздел
«Проверка файла»). После одобрения заявки подпись будет у exe, который собирает
workflow `.github/workflows/sign.yml`.

## Роли

- Authors (доступ к коммитам в репозиторий): [pigibabay-tech](https://github.com/pigibabay-tech) — владелец репозитория.
- Reviewers (ревью изменений): [pigibabay-tech](https://github.com/pigibabay-tech).
- Approvers (одобрение каждого запроса на подпись): [pigibabay-tech](https://github.com/pigibabay-tech).

## Приватность

Программа не передаёт данные во внешние системы, не использует сетевые
соединения и не собирает статистику.

This program will not transfer any information to other networked systems unless specifically requested by the user or the person installing or operating it.
