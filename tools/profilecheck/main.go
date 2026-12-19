package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
)

const usage = `Usage: profilecheck [--syntax-only] [--xray PATH] [--curl PATH]

Ссылка VLESS или HTTPS-подписка передаётся скрытым вводом через stdin.
Проверяется до пяти уникальных профилей TCP/RAW. По умолчанию выполняется
HTTPS-проверка через Xray. Если его нет, используется временная сборка.
--syntax-only проверяет формат и не подключается к VLESS-серверу.
`

func main() {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	os.Exit(run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(ctx context.Context, args []string, input io.Reader, output, errorOutput io.Writer) int {
	flags := flag.NewFlagSet("profilecheck", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	syntaxOnly := flags.Bool("syntax-only", false, "")
	xrayName := flags.String("xray", "", "")
	curlName := flags.String("curl", "", "")
	if err := flags.Parse(args); errors.Is(err, flag.ErrHelp) {
		fmt.Fprint(output, usage)
		return 0
	} else if err != nil || flags.NArg() != 0 {
		fmt.Fprintln(errorOutput, "Передавайте ссылку через скрытый ввод, доступные параметры показывает --help.")
		return 2
	}

	profiles, skipped, err := readProfiles(ctx, input)
	if err != nil {
		fmt.Fprintf(errorOutput, "Результат: формат или тип ссылки не подошёл либо подписка недоступна. %s.\n", profileInputMessage(err))
		return 1
	}
	fmt.Fprintf(output, "Формат принят. Поддерживаемых профилей для проверки: %d.\n", len(profiles))
	if skipped != 0 {
		fmt.Fprintf(output, "Неподдерживаемых или некорректных записей среди просмотренных: %d.\n", skipped)
	}
	if *syntaxOnly && *xrayName == "" {
		fmt.Fprintln(output, "Результат: ссылка пригодна по формату. Работоспособность соединения ещё не проверена.")
		return 0
	}
	xray, err := findExecutable(*xrayName, "xray", false)
	if err != nil {
		fmt.Fprintln(errorOutput, err)
		return 1
	}
	curl := ""
	if !*syntaxOnly {
		curl, err = findExecutable(*curlName, "curl", true)
		if err != nil {
			fmt.Fprintln(errorOutput, err)
			return 1
		}
		if xray == "" {
			fmt.Fprintln(output, "Скачиваем временный Xray для этой проверки. Он будет удалён после завершения.")
			var cleanup func()
			xray, cleanup, err = temporaryXray(ctx)
			if err != nil {
				fmt.Fprintf(errorOutput, "Подключение не проверено: %s.\n", err)
				return 1
			}
			defer cleanup()
		}
	}
	passed := 0
	for index, p := range profiles {
		if ctx.Err() != nil {
			fmt.Fprintln(errorOutput, "Проверка прервана.")
			return 1
		}
		fmt.Fprintf(output, "Профиль %d: ", index+1)
		if err := testConfig(ctx, xray, p); err != nil {
			fmt.Fprintln(output, "формат принят, но Xray не принял конфигурацию этого профиля.")
			continue
		}
		if *syntaxOnly {
			fmt.Fprintln(output, "настройки приняты Xray. Подключение не проверялось.")
		} else if err := probeProfile(ctx, xray, curl, p); err != nil {
			fmt.Fprintln(output, "настройки приняты Xray, но HTTPS через туннель из этой сети не прошёл.")
			continue
		} else {
			fmt.Fprintln(output, "работает. HTTPS-запрос через VLESS прошёл.")
		}
		passed++
	}
	if ctx.Err() != nil {
		fmt.Fprintln(errorOutput, "Проверка прервана.")
		return 1
	}
	if passed == 0 {
		fmt.Fprintln(output, "Результат: ни один профиль не прошёл выбранную проверку.")
		return 1
	}
	if !*syntaxOnly {
		fmt.Fprintf(output, "Результат: подключение работает у %d из %d проверенных профилей.\n", passed, len(profiles))
	}
	return 0
}

func findExecutable(explicit, fallback string, required bool) (string, error) {
	name := fallback
	if explicit != "" {
		name = explicit
	}
	path, err := exec.LookPath(name)
	if err != nil && (explicit != "" || required) {
		return "", fmt.Errorf("для этой проверки нужен %s, укажите действительный путь (--%s)", fallback, fallback)
	}
	return path, nil
}

func readProfiles(ctx context.Context, input io.Reader) ([]profile, int, error) {
	if file, ok := input.(*os.File); ok {
		if info, err := file.Stat(); err == nil && (info.Mode()&os.ModeCharDevice) != 0 {
			return nil, 0, errors.New("use a hidden-input prompt and pipe the value into stdin")
		}
	}
	body, err := io.ReadAll(io.LimitReader(input, maxKeyBytes+1))
	if err != nil {
		return nil, 0, errors.New("stdin could not be read")
	}
	if len(body) > maxKeyBytes {
		return nil, 0, errors.New("stdin exceeds the size limit")
	}
	value := strings.TrimSpace(strings.TrimPrefix(string(body), "\uFEFF"))
	if strings.ContainsAny(value, "\r\n") {
		return nil, 0, errors.New("provide one VLESS URI or one HTTPS subscription URL")
	}
	if strings.HasPrefix(strings.ToLower(value), "https://") {
		subscription, err := fetchSubscription(ctx, value)
		if err != nil {
			return nil, 0, err
		}
		profiles, invalid := collectProfiles(subscription)
		if len(profiles) == 0 {
			return nil, 0, errors.New("subscription contains no supported VLESS profiles")
		}
		return profiles, invalid, nil
	}
	p, err := parseProfile(value)
	if err != nil {
		return nil, 0, err
	}
	return []profile{p}, 0, nil
}

func profileInputMessage(err error) string {
	message := err.Error()
	switch {
	case strings.Contains(message, "subscription contains"):
		return "в подписке нет поддерживаемых TCP/RAW VLESS-профилей"
	case strings.Contains(message, "redirect"):
		return "подписка перенаправляет запрос, нужна конечная HTTPS-ссылка"
	case strings.Contains(message, "subscription"):
		return "проверьте адрес подписки и доступность её сервера"
	case strings.Contains(message, "unsupported"), strings.Contains(message, "only "):
		return "в этом мастере поддерживаются VLESS TCP/RAW с TLS или REALITY"
	default:
		return "вставьте целиком одну ссылку vless:// или HTTPS-адрес подписки"
	}
}
