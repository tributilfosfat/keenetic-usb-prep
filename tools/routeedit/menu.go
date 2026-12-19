package main

import (
	"bufio"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

var labels = map[string]string{
	"geoip:private": "локальная сеть",
	"domain:max.ru": "MAX и поддомены max.ru", "geosite:vk": "сервисы и домены VK",
	"geosite:category-bank-ru": "российские банки", "geosite:category-gov-ru": "российские госресурсы",
	"geosite:avito": "Авито", "geosite:ozon": "Ozon", "domain:ru": "все домены .ru",
	"domain:xn--p1ai": "все домены .рф", "domain:su": "все домены .su",
	"geosite:category-ru": "российские сервисы из списка GeoSite", "geoip:ru": "российские IP-адреса",
	"geosite:whatsapp": "WhatsApp", "geosite:facebook": "Facebook",
	"geosite:cn": "китайские домены", "geoip:cn": "китайские IP-адреса",
}

func friendlyMatch(match string) string {
	if label := labels[match]; label != "" {
		return label
	}
	kind, value, _ := strings.Cut(match, ":")
	switch kind {
	case "domain":
		return value + " и поддомены"
	case "full":
		return "только " + value
	case "cidr":
		return value
	case "geosite":
		return "список доменов " + value
	case "geoip":
		return "IP-адреса региона " + strings.ToUpper(value)
	}
	return match
}

func routeDescription(item rule) string {
	action := map[string]string{"direct": "напрямую", "proxy": "через туннель", "block": "блокировать"}[item.Target]
	return friendlyMatch(item.Match) + " → " + action
}

func displayedRule(item rule) string {
	outbound := toXrayRule(item)
	field, values := "DOMAIN", outbound.Domain
	if len(outbound.IP) != 0 {
		field, values = "IP", outbound.IP
	}
	return fmt.Sprintf("%s  [%s %s · outboundTag=%s]", routeDescription(item), field, strings.Join(values, ", "), outbound.OutboundTag)
}

func showEditable(out io.Writer, rules []rule) {
	if len(rules) == 0 {
		fmt.Fprintln(out, "  Список пуст.")
	}
	for i, item := range rules {
		fmt.Fprintf(out, "  %d  %s\n", i+1, displayedRule(item))
	}
}

func routingMenu(state, baseline, action string, input io.Reader, out io.Writer) error {
	reader := bufio.NewScanner(input)
	read := func(prompt string) string {
		fmt.Fprint(out, prompt)
		if !reader.Scan() {
			return "0"
		}
		return strings.TrimSpace(reader.Text())
	}
	choose := func(prompt string, max, ifEmpty int) int {
		for {
			answer := read(prompt)
			if answer == "" {
				return ifEmpty
			}
			n, err := strconv.Atoi(answer)
			if err == nil && n >= 0 && n <= max {
				return n
			}
			fmt.Fprintf(out, "Введите номер от 0 до %d.\n", max)
		}
	}
	var selected rule
	index := -1
	if action != "add-menu" {
		rules, err := loadRules(state, baseline)
		if err != nil {
			return err
		}
		if action == "edit-menu" {
			fmt.Fprintln(out, "Какие правила можно обновить:")
		} else {
			fmt.Fprintln(out, "Какие правила можно удалить:")
		}
		showEditable(out, rules)
		if len(rules) == 0 {
			return nil
		}
		n := choose("Номер правила (0 — назад): ", len(rules), 0)
		if n == 0 {
			return nil
		}
		index, selected = n-1, rules[n-1]
		if action == "remove-menu" {
			if err := editState(state, baseline, func(current []rule) ([]rule, error) {
				if index >= len(current) || current[index] != selected {
					return nil, errors.New("список изменился, откройте удаление заново")
				}
				return append(current[:index], current[index+1:]...), nil
			}); err != nil {
				return err
			}
			fmt.Fprintf(out, "Удалено: %s.\n", routeDescription(selected))
			return nil
		}
		fmt.Fprintf(out, "Сейчас: %s\n", displayedRule(selected))
	}

	fmt.Fprintln(out, "Куда отправлять трафик?\n  1  Напрямую\n  2  Через туннель\n  3  Блокировать\n  0  Назад")
	targets := []string{"", "direct", "proxy", "block"}
	defaultTarget := 0
	for number, target := range targets {
		if selected.Target == target {
			defaultTarget = number
		}
	}
	prompt := "Действие: "
	if index >= 0 {
		prompt = fmt.Sprintf("Действие [%d, Enter — оставить]: ", defaultTarget)
	}
	n := choose(prompt, 3, defaultTarget)
	if n == 0 {
		return nil
	}
	target := targets[n]

	fmt.Fprintln(out, "По какому условию?\n  1  Домен вместе с поддоменами\n  2  Только этот домен\n  3  IP-адрес или подсеть\n  4  Категория доменов GeoSite\n  5  Страна по GeoIP")
	prompt, maxType, defaultType := "Тип: ", 5, 0
	if index >= 0 {
		fmt.Fprintln(out, "  6  Оставить текущее условие")
		prompt, maxType, defaultType = "Тип [6, Enter — оставить]: ", 6, 6
	}
	fmt.Fprintln(out, "  0  Назад")
	n = choose(prompt, maxType, defaultType)
	if n == 0 {
		return nil
	}
	match := selected.Match
	if n != 6 {
		kind := []string{"", "domain", "full", "cidr", "geosite", "geoip"}[n]
		prompt := []string{"", "Домен, например example.org или *.example.org (0 — назад): ", "Имя, например login.example.org (0 — назад): ", "Адрес или подсеть, например 203.0.113.8 или 203.0.113.0/24 (0 — назад): ", "Имя категории, например whatsapp (0 — назад): ", "Код страны, например jp (0 — назад): "}[n]
		for {
			raw := read(prompt)
			if raw == "0" {
				return nil
			}
			value, ok := normalizeMenuValue(kind, raw)
			if ok {
				match = kind + ":" + value
				break
			}
			fmt.Fprintln(out, "Не удалось разобрать значение. Сверьтесь с примером.")
		}
	}

	if index < 0 {
		item := rule{"user-" + strings.ToLower(rand.Text()), target, match}
		if err := editState(state, baseline, func(rules []rule) ([]rule, error) {
			return append(rules, item), nil
		}); err != nil {
			return err
		}
		fmt.Fprintf(out, "Добавлено: %s. Правило сохранено только в локальном списке.\n", routeDescription(item))
		return nil
	}

	item := rule{selected.ID, target, match}
	if item == selected {
		fmt.Fprintln(out, "Правило осталось прежним.")
		return nil
	}
	fmt.Fprintf(out, "Будет: %s\n", displayedRule(item))
	if choose("1 — сохранить, 0 — отменить: ", 1, 0) == 0 {
		return nil
	}
	var backup string
	if err := editState(state, baseline, func(current []rule) ([]rule, error) {
		if index >= len(current) || current[index] != selected {
			return nil, errors.New("список изменился, откройте обновление заново")
		}
		next := append([]rule(nil), current...)
		next[index] = item
		if err := validateRules(next); err != nil {
			return nil, err
		}
		var err error
		backup, err = backupRoutes(state, current)
		if err != nil {
			return nil, fmt.Errorf("не удалось сделать копию маршрутов: %w", err)
		}
		return next, nil
	}); err != nil {
		return err
	}
	fmt.Fprintf(out, "Обновлено: %s. Изменение сохранено в локальном списке.\nКопия прежнего списка: %s\n", routeDescription(item), backup)
	fmt.Fprintf(out, "Для отката закройте мастер и замените этой копией %s.\n", state)
	return nil
}

func backupRoutes(state string, current []rule) (string, error) {
	timestamp := time.Now().UTC().Format("20060102T150405Z")
	copyFile, err := os.CreateTemp(filepath.Dir(state), "routes-before-edit-"+timestamp+"-*.json")
	if err != nil {
		return "", err
	}
	err = encode(copyFile, current)
	if closeErr := copyFile.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		_ = os.Remove(copyFile.Name())
		return "", err
	}
	return copyFile.Name(), nil
}

func normalizeMenuValue(kind, value string) (string, bool) {
	value = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(value)), kind+":")
	switch kind {
	case "domain", "full":
		if kind == "domain" {
			value = strings.TrimPrefix(strings.TrimPrefix(value, "*"), ".")
		}
		value = strings.TrimSuffix(value, ".")
	case "cidr":
		if addr, err := netip.ParseAddr(value); err == nil && addr.Zone() == "" {
			value = netip.PrefixFrom(addr, addr.BitLen()).String()
		} else if prefix, err := netip.ParsePrefix(value); err == nil {
			value = prefix.Masked().String()
		}
	}
	return value, validMatch(kind, value)
}
