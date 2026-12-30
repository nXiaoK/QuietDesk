package wire

type IDSecurityPolicy struct {
	MinCodeStyle       string `json:"minCodeStyle"`
	AllowManual        bool   `json:"allowManual"`
	AllowFixedPassword bool   `json:"allowFixedPassword"`
	MinFixedPassword   int    `json:"minFixedPassword"`
}

func (p *IDSecurityPolicy) Effective() IDSecurityPolicy {
	if p == nil {
		return IDSecurityPolicy{MinCodeStyle: "digits6", AllowManual: true, AllowFixedPassword: true, MinFixedPassword: 8}
	}
	return *p
}

func (p IDSecurityPolicy) Valid() bool {
	return idCodeStrength(p.MinCodeStyle) > 0 && p.MinFixedPassword >= 8 && p.MinFixedPassword <= 64
}

func (p IDSecurityPolicy) AllowsCodeStyle(style string) bool {
	strength := idCodeStrength(style)
	return strength > 0 && strength >= idCodeStrength(p.MinCodeStyle)
}

func idCodeStrength(style string) int {
	switch style {
	case "digits6":
		return 1
	case "alnum6":
		return 2
	case "alnum8":
		return 3
	default:
		return 0
	}
}
