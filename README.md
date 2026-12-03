# PS-COMA

Минимальное меню PowerShell-скриптов для Windows. Запустите в Windows PowerShell 5.1 или PowerShell 7.x, например в Windows Terminal:

```powershell
irm https://raw.githubusercontent.com/nickkho0201/ps-coma/main/coma.ps1 | iex
```

Стрелки выбирают пункт, `Enter` его запускает, `1`–`9` запускают пункт по номеру, `Esc` закрывает меню. После завершения инструмента `Enter` возвращает в меню. `Ctrl+C` в меню выходит из него; во время запуска обработка прерывания зависит от консоли и инструмента.

Инструмент запускается в текущем терминале в отдельном PowerShell той же версии, без загрузки пользовательского профиля. Он не должен зависеть от функций или псевдонимов из профиля. Хаб не повышает права: при необходимости UAC запрашивает сам инструмент.

Для запуска нужны интерактивная консоль и доступ к GitHub Raw. Команда `irm | iex` сразу исполняет удалённый код, а содержимое ветки `main` может меняться. Используйте её только для кода, которому доверяете.

## Независимый запуск инструментов

### Активация Windows и Office (MAS)

Команда загружает и сразу запускает [Microsoft Activation Scripts (MAS)](https://github.com/massgravel/Microsoft-Activation-Scripts) — сторонний инструмент для активации Windows и Microsoft Office. После запуска открывается интерактивное меню, в котором можно выбрать способ активации или открыть инструменты диагностики.

В PS-COMA выберите пункт `02`. Для независимого запуска из PowerShell:

```powershell
irm https://get.activated.win | iex
```

### Переключение параметра предупреждения RDP

[Toggle-RedirectionWarningDialogVersion.ps1](./Toggle-RedirectionWarningDialogVersion.ps1) проверяет параметр `RedirectionWarningDialogVersion` в разделе `HKLM\Software\Policies\Microsoft\Windows NT\Terminal Services\Client`. Если параметра нет, скрипт создаёт его как `REG_DWORD` со значением `1`. Если параметр есть, скрипт предлагает подтвердить его удаление. При необходимости Windows запрашивает права администратора через UAC.

Запуск из PowerShell:

```powershell
irm https://raw.githubusercontent.com/nickkho0201/ps-coma/main/Toggle-RedirectionWarningDialogVersion.ps1 | iex
```

При ошибке код завершения доступен в `$LASTEXITCODE`; текущая оболочка остаётся открытой.
