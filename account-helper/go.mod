module quietdesk/account-helper

go 1.27.4

require (
	github.com/google/uuid v1.6.0
	golang.org/x/crypto v0.59.0
	quietdesk/account v0.0.0
)

replace quietdesk/account => ../account

require (
	golang.org/x/sys v0.50.0 // indirect
	quietdesk/relay v0.0.0 // indirect
)

replace quietdesk/relay => ../relay
