package main

import (
	"bufio"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"strconv"
	"strings"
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

func showEditable(out io.Writer, rules []rule) {
	if len(rules) == 0 {
		fmt.Fprintln(out, "  Список пуст.")
	}
	for i, item := range rules {
		fmt.Fprintf(out, "  %d  %s\n", i+1, routeDescription(item))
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
	choose := func(prompt string, max int) int {
		for {
			n, err := strconv.Atoi(read(prompt))
			if err == nil && n >= 0 && n <= max {
				return n
			}
			fmt.Fprintf(out, "Введите номер от 0 до %d.\n", max)
		}
	}
	if action == "remove-menu" {
		rules, err := loadRules(state, baseline)
		if err != nil {
			return err
		}
		fmt.Fprintln(out, "Какие правила можно удалить:")
		showEditable(out, rules)
		if len(rules) == 0 {
			return nil
		}
		n := choose("Номер правила (0 — назад): ", len(rules))
		if n == 0 {
			return nil
		}
		selected := rules[n-1]
		if err := editState(state, baseline, func(current []rule) ([]rule, error) {
			if n > len(current) || current[n-1] != selected {
				return nil, errors.New("список изменился, откройте удаление заново")
			}
			return append(current[:n-1], current[n:]...), nil
		}); err != nil {
			return err
		}
		fmt.Fprintf(out, "Удалено: %s.\n", routeDescription(selected))
		return nil
	}
	fmt.Fprintln(out, "Куда отправлять трафик?\n  1  Напрямую\n  2  Через туннель\n  3  Блокировать\n  0  Назад")
	n := choose("Действие: ", 3)
	if n == 0 {
		return nil
	}
	target := []string{"", "direct", "proxy", "block"}[n]
	fmt.Fprintln(out, "Что добавить?\n  1  Домен вместе с поддоменами\n  2  Только этот домен\n  3  IP-адрес или подсеть\n  4  Категорию доменов GeoSite\n  5  Страну по GeoIP\n  0  Назад")
	n = choose("Тип: ", 5)
	if n == 0 {
		return nil
	}
	kind := []string{"", "domain", "full", "cidr", "geosite", "geoip"}[n]
	prompt := []string{"", "Домен, например example.org или *.example.org (0 — назад): ", "Имя, например login.example.org (0 — назад): ", "Адрес или подсеть, например 203.0.113.8 или 203.0.113.0/24 (0 — назад): ", "Имя категории, например whatsapp (0 — назад): ", "Код страны, например jp (0 — назад): "}[n]
	for {
		raw := read(prompt)
		if raw == "0" {
			return nil
		}
		value, ok := normalizeMenuValue(kind, raw)
		if !ok {
			fmt.Fprintln(out, "Не удалось разобрать значение. Сверьтесь с примером.")
			continue
		}
		match := kind + ":" + value
		sum := sha256.Sum256([]byte(match))
		item := rule{fmt.Sprintf("user-%x", sum[:8]), target, match}
		if err := editState(state, baseline, func(rules []rule) ([]rule, error) {
			return append(rules, item), nil
		}); err != nil {
			return err
		}
		fmt.Fprintf(out, "Добавлено: %s. Правило сохранено только в локальном списке.\n", routeDescription(item))
		return nil
	}
}

func normalizeMenuValue(kind, value string) (string, bool) {
	value = strings.ToLower(strings.TrimSpace(value))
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
