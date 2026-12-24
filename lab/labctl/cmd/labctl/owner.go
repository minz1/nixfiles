package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/netip"
	"strconv"
	"strings"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/authenticator"
	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/browser"
	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/fixtures"
)

var errResolve = errors.New("--resolve needs host:port=address:port")

type owner struct {
	origin  string
	create  string
	config  browser.Config
	browser *browser.Browser
}

func (o *owner) flags(name string) *flag.FlagSet {
	o.config.Resolve = map[string]string{}
	flags := flag.NewFlagSet(name, flag.ContinueOnError)
	flags.StringVar(&o.origin, "origin", "https://broker.minz1.com", "origin of the broker's UI")
	flags.Func("source", "source address of every connection", func(value string) error {
		address, err := netip.ParseAddr(value)
		o.config.Source = address
		return err
	})
	flags.Func("resolve", "connect to another address, host:port=address:port, repeatable", func(value string) error {
		from, to, ok := strings.Cut(value, "=")
		if !ok {
			return errResolve
		}
		o.config.Resolve[from] = to
		return nil
	})
	return flags
}

func (o *owner) signIn(ctx context.Context, p program) error {
	roots, err := fixtures.Roots()
	if err != nil {
		return err
	}
	o.config.Origin, o.config.Roots, o.config.Now = o.origin, roots, p.now
	if o.browser, err = browser.New(o.config); err != nil {
		return err
	}
	result, err := o.browser.SignIn(ctx)
	if err != nil {
		return err
	}
	if result.Refused() {
		return p.report(result)
	}
	return nil
}

func (o *owner) request(ctx context.Context, p program, flags *flag.FlagSet, args []string) (string, error) {
	flags.StringVar(&o.create, "create", "", "ask for a noop with this reason first, instead of naming a request")
	if err := flags.Parse(args); err != nil {
		return "", err
	}
	if (o.create == "") == (flags.NArg() == 0) || flags.NArg() > 1 {
		return "", fmt.Errorf("%w: %s takes one request ID or --create", errUsage, flags.Name())
	}
	if err := o.signIn(ctx, p); err != nil {
		return "", err
	}
	if o.create == "" {
		return flags.Arg(0), nil
	}
	made, err := o.browser.Create(ctx, o.create)
	if err != nil {
		return "", err
	}
	if made.Refused() {
		return "", p.report(made)
	}
	return made.ID, nil
}

func (p program) report(r browser.Result) error {
	if err := json.NewEncoder(p.out).Encode(r); err != nil {
		return err
	}
	if r.Refused() {
		return fmt.Errorf("%w: %d %s", errRefused, r.Status, r.Error)
	}
	return nil
}

func approve(ctx context.Context, p program, args []string) error {
	var o owner
	flags := o.flags("approve")
	name := flags.String("passkey", "phone", "phone, yubikey, or stranger, which is never pinned")
	tamper := authenticator.TamperNone
	usage := fmt.Sprintf("send a bad assertion: %q", authenticator.Tampers())
	flags.Func("tamper", usage, func(value string) error {
		var err error
		tamper, err = authenticator.ParseTamper(value)
		return err
	})
	var count *uint32
	flags.Func("sign-count", "signature counter to send; a passkey that counts sends the Unix time without it",
		func(value string) error {
			parsed, err := strconv.ParseUint(value, 10, 32)
			if err == nil {
				count = new(uint32(parsed))
			}
			return err
		})
	id, err := o.request(ctx, p, flags, args)
	if err != nil {
		return err
	}
	key, err := fixtures.Passkey(*name)
	if err != nil {
		return err
	}
	key.SignCount = count
	result, err := o.browser.Approve(ctx, browser.Approval{
		ID: id, Passkey: key, Tamper: tamper, Force: *name == "stranger",
	})
	if err != nil {
		return err
	}
	return p.report(result)
}

func deny(ctx context.Context, p program, args []string) error {
	var o owner
	id, err := o.request(ctx, p, o.flags("deny"), args)
	if err != nil {
		return err
	}
	result, err := o.browser.Deny(ctx, id)
	if err != nil {
		return err
	}
	return p.report(result)
}

func freeze(ctx context.Context, p program, args []string) error {
	var o owner
	flags := o.flags("freeze")
	if err := parse(flags, args, 1); err != nil {
		return err
	}
	if err := o.signIn(ctx, p); err != nil {
		return err
	}
	result, err := o.browser.Freeze(ctx, flags.Arg(0))
	if err != nil {
		return err
	}
	return p.report(result)
}
