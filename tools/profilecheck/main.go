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
	"path/filepath"
	"strings"
	"syscall"
)

const usage = `Usage: profilecheck [--syntax-only] [--xray PATH] [--curl PATH]

Ссылка VLESS или HTTPS-подписка передаётся через стандартный ввод.
Проверяется до пяти уникальных профилей TCP/RAW. По умолчанию выполняется
HTTPS-проверка через Xray. Если его нет, используется временная сборка.
--syntax-only проверяет формат и не подключается к VLESS-серверу.
`

const (
	checkPassed    = 0
	checkUnproven  = 1
	checkBadInput  = 2
	checkCancelled = 130
)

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
		fmt.Fprintln(errorOutput, "Ссылку нужно передать через стандартный ввод. Доступные параметры показывает --help.")
		return checkBadInput
	}

	profiles, skipped, err := readProfiles(ctx, input, output)
	if ctx.Err() != nil {
		return cancelled(output)
	}
	if err != nil {
		fmt.Fprintf(errorOutput, "Результат: формат или тип ссылки не подошёл либо подписка недоступна. %s.\n", profileInputMessage(err))
		return checkBadInput
	}
	fmt.Fprintf(output, "Формат принят. Поддерживаемых профилей для проверки: %d.\n", len(profiles))
	if skipped != 0 {
		fmt.Fprintf(output, "Неподдерживаемых или некорректных записей среди просмотренных: %d.\n", skipped)
	}
	if *syntaxOnly && *xrayName == "" {
		fmt.Fprintln(output, "Результат: ссылка пригодна по формату. Работоспособность соединения ещё не проверена.")
		return checkPassed
	}
	xray, err := findExecutable(*xrayName, "xray", false)
	if err != nil {
		return unproven(errorOutput, err)
	}
	curl := ""
	xrayReady := false
	if !*syntaxOnly {
		curl, err = findExecutable(*curlName, "curl", true)
		if err != nil {
			return unproven(errorOutput, err)
		}
		if xray != "" && *xrayName == "" {
			version, versionErr := installedXrayVersion(ctx, xray)
			if versionErr != nil || "v"+version != xrayRelease {
				fmt.Fprintf(output, "Найдена другая или недоступная сборка Xray. Для проверки использую временную %s.\n", xrayRelease)
				xray = ""
			} else {
				xrayReady = true
				fmt.Fprintf(output, "Для проверки использую уже установленный Xray %s.\n", version)
			}
		}
		if ctx.Err() != nil {
			return cancelled(output)
		}
		if xray == "" {
			fmt.Fprintln(output, "Скачиваю временный Xray с GitHub (до 90 секунд).")
			var cleanup func() error
			xray, cleanup, err = temporaryXray(ctx, output)
			if err != nil {
				if ctx.Err() != nil {
					return cancelled(output)
				}
				return unproven(errorOutput, err)
			}
			defer func() {
				if err := cleanup(); err == nil {
					fmt.Fprintln(output, "Временный Xray удалён.")
				} else {
					fmt.Fprintf(errorOutput, "Не удалось удалить временный каталог Xray %s.\n", filepath.Dir(xray))
				}
			}()
		}
	}
	if !xrayReady {
		if _, err := installedXrayVersion(ctx, xray); err != nil {
			if ctx.Err() != nil {
				return cancelled(output)
			}
			return unproven(errorOutput, err)
		}
	}
	passed := 0
	noHTTPS := 0
	for index, p := range profiles {
		if ctx.Err() != nil {
			return cancelled(output)
		}
		fmt.Fprintf(output, "\nПрофиль %d из %d. Проверяю конфигурацию Xray…\n", index+1, len(profiles))
		if err := testConfig(ctx, xray, p); err != nil {
			if ctx.Err() != nil {
				return cancelled(output)
			}
			fmt.Fprintln(output, err)
			continue
		}
		if *syntaxOnly {
			fmt.Fprintln(output, "Xray принял настройки.")
		} else {
			fmt.Fprintln(output, "Xray принял настройки. Проверяю HTTPS через VLESS (до 20 секунд)…")
			if err := probeProfile(ctx, xray, curl, p); err != nil {
				if ctx.Err() != nil {
					return cancelled(output)
				}
				fmt.Fprintln(output, err)
				if errors.Is(err, errHTTPSProbe) {
					noHTTPS++
				}
				continue
			}
			fmt.Fprintln(output, "Работает. HTTPS-запрос через VLESS прошёл.")
		}
		passed++
	}
	if ctx.Err() != nil {
		return cancelled(output)
	}
	switch {
	case *syntaxOnly:
		fmt.Fprintf(output, "Результат: Xray принял настройки %d из %d профилей. Соединение не проверялось.\n", passed, len(profiles))
	case passed != 0:
		fmt.Fprintf(output, "Результат: подключение работает у %d из %d проверенных профилей.\n", passed, len(profiles))
	case noHTTPS != 0:
		fmt.Fprintf(output, "Результат: подключение не подтверждено. На тестовый HTTPS-запрос не ответили %d из %d профилей.\n", noHTTPS, len(profiles))
	default:
		fmt.Fprintln(output, "Результат: проверка не дошла до успешного HTTPS-запроса. Причина указана для каждого профиля выше.")
	}
	if passed != 0 {
		return checkPassed
	}
	return checkUnproven
}

func cancelled(output io.Writer) int {
	fmt.Fprintln(output, "Результат: проверка прервана. Соединение не подтверждено.")
	return checkCancelled
}

func unproven(output io.Writer, err error) int {
	fmt.Fprintf(output, "Результат: подключение не проверено. %s.\n", err)
	return checkUnproven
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

func readProfiles(ctx context.Context, input io.Reader, output io.Writer) ([]profile, int, error) {
	if file, ok := input.(*os.File); ok {
		if info, err := file.Stat(); err == nil && (info.Mode()&os.ModeCharDevice) != 0 {
			return nil, 0, errors.New("enter the link in the menu or pipe it into stdin")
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
		fmt.Fprintln(output, "Загружаю подписку по HTTPS (до 15 секунд)…")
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
