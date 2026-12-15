package geoip

import (
	_ "embed"
	"errors"
	"net"
	"strings"
	"sync"

	maxminddb "github.com/oschwald/maxminddb-golang"
)

//go:embed geoip.db
var db []byte

var (
	dbOnce = sync.OnceValues(func() (*maxminddb.Reader, error) {
		db, err := maxminddb.FromBytes(db)
		if err != nil {
			return nil, err
		}
		return db, nil
	})
)

type IPInfo struct {
	Country       string `maxminddb:"country"`
	CountryName   string `maxminddb:"country_name"`
	Continent     string `maxminddb:"continent"`
	ContinentName string `maxminddb:"continent_name"`
}

// GeoLiteRecord supports the MaxMind GeoLite2 country schema, where country and
// continent are maps with iso_code/code fields instead of plain strings.
type GeoLiteRecord struct {
	Country struct {
		ISOCode string `maxminddb:"iso_code"`
	} `maxminddb:"country"`
	Continent struct {
		Code string `maxminddb:"code"`
	} `maxminddb:"continent"`
}

func Lookup(ip net.IP) (string, error) {
	db, err := dbOnce()
	if err != nil {
		return "", err
	}

	var record IPInfo
	err = db.Lookup(ip, &record)
	if err != nil {
		var geoLite GeoLiteRecord
		if err2 := db.Lookup(ip, &geoLite); err2 != nil {
			return "", err
		}
		if geoLite.Country.ISOCode != "" {
			return strings.ToLower(geoLite.Country.ISOCode), nil
		}
		if geoLite.Continent.Code != "" {
			return strings.ToLower(geoLite.Continent.Code), nil
		}
		return "", errors.New("IP not found")
	}

	if record.Country != "" {
		return strings.ToLower(record.Country), nil
	} else if record.Continent != "" {
		return strings.ToLower(record.Continent), nil
	}

	return "", errors.New("IP not found")
}
