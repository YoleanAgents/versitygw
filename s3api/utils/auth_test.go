// Copyright 2023 Versity Software
// This file is licensed under the Apache License, Version 2.0
// (the "License"); you may not use this file except in compliance
// with the License.  You may obtain a copy of the License at
//
//   http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

package utils

import (
	"fmt"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/gofiber/fiber/v2"
	"github.com/valyala/fasthttp/fasthttputil"
	v4 "github.com/versity/versitygw/aws/signer/v4"
)

func TestAuthParse(t *testing.T) {
	vectors := []struct {
		name    string // name of test string
		authstr string // Authorization string
		algo    string
		sig     string
	}{
		{
			name:    "restic",
			authstr: "AWS4-HMAC-SHA256 Credential=user/20240116/us-east-1/s3/aws4_request,SignedHeaders=content-md5;host;x-amz-content-sha256;x-amz-date;x-amz-decoded-content-length,Signature=d5199fc7f3aa35dd3d400427be2ae4c98bfad390785280cbb9eea015b51e12ac",
			algo:    "AWS4-HMAC-SHA256",
			sig:     "d5199fc7f3aa35dd3d400427be2ae4c98bfad390785280cbb9eea015b51e12ac",
		},
		{
			name:    "aws eaxample",
			authstr: "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-date, Signature=fe5f80f77d5fa3beca038a248ff027d0445342fe2855ddc963176630326f1024",
			algo:    "AWS4-HMAC-SHA256",
			sig:     "fe5f80f77d5fa3beca038a248ff027d0445342fe2855ddc963176630326f1024",
		},
		{
			name:    "s3browser",
			authstr: "AWS4-HMAC-SHA256 Credential=access_key/20240206/us-east-1/s3/aws4_request,SignedHeaders=host;user-agent;x-amz-content-sha256;x-amz-date, Signature=37a35d96998d786113ad420c57c22c5433f6aca74f88f26566caa047fc3601c6",
			algo:    "AWS4-HMAC-SHA256",
			sig:     "37a35d96998d786113ad420c57c22c5433f6aca74f88f26566caa047fc3601c6",
		},
	}

	for _, v := range vectors {
		t.Run(v.name, func(t *testing.T) {
			data, err := ParseAuthorization(v.authstr)
			if err != nil {
				t.Fatal(err)
			}
			if data.Algorithm != v.algo {
				t.Errorf("algo got %v, expected %v", data.Algorithm, v.algo)
			}
			if data.Signature != v.sig {
				t.Errorf("signature got %v, expected %v", data.Signature, v.sig)
			}
		})
	}
}

// 2024/02/06 21:03:28 Request headers:
// 2024/02/06 21:03:28 Host: 172.21.0.160:11000
// 2024/02/06 21:03:28 User-Agent: S3 Browser/11.5.7 (https://s3browser.com)
// 2024/02/06 21:03:28 Authorization: AWS4-HMAC-SHA256 Credential=access_key/20240206/us-east-1/s3/aws4_request,SignedHeaders=host;user-agent;x-amz-content-sha256;x-amz-date, Signature=37a35d96998d786113ad420c57c22c5433f6aca74f88f26566caa047fc3601c6
// 2024/02/06 21:03:28 X-Amz-Content-Sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
// 2024/02/06 21:03:28 X-Amz-Date: 20240206T210328Z
func Test_Client_UserAgent(t *testing.T) {
	signedHdrs := []string{"host", "user-agent", "x-amz-content-sha256", "x-amz-date"}
	access := "access_key"
	secret := "secret_key"
	region := "us-east-1"
	host := "172.21.0.160:11000"
	agent := "S3 Browser/11.5.7 (https://s3browser.com)"
	expectedSig := "37a35d96998d786113ad420c57c22c5433f6aca74f88f26566caa047fc3601c6"
	dateStr := "20240206T210328Z"

	app := fiber.New(fiber.Config{DisableStartupMessage: true})

	tdate, err := time.Parse(iso8601Format, dateStr)
	if err != nil {
		t.Fatal(err)
	}

	app.Get("/", func(c *fiber.Ctx) error {
		req, err := createHttpRequestFromCtx(c, signedHdrs, int64(c.Request().Header.ContentLength()), true)
		if err != nil {
			t.Fatal(err)
		}

		req.Host = host
		req.Header.Set("X-Amz-Content-Sha256", zeroLenSig)

		signer := v4.NewSigner()

		signErr := signer.SignHTTP(req.Context(),
			aws.Credentials{
				AccessKeyID:     access,
				SecretAccessKey: secret,
			},
			req, zeroLenSig, service, region, tdate, signedHdrs,
			func(options *v4.SignerOptions) {
				options.DisableURIPathEscaping = true
			})
		if signErr != nil {
			t.Fatalf("sign generated http request: %v", err)
		}

		genAuth, err := ParseAuthorization(req.Header.Get("Authorization"))
		if err != nil {
			return err
		}

		if genAuth.Signature != expectedSig {
			t.Errorf("SIG: %v\nexpected: %v\n", genAuth.Signature, expectedSig)
		}

		return c.Send(c.Request().Header.UserAgent())
	})

	ln := fasthttputil.NewInmemoryListener()
	go func() {
		err := app.Listener(ln)
		if err != nil {
			panic(err)
		}
	}()

	c := fiber.AcquireClient()
	c.UserAgent = agent
	a := c.Get("http://example.com")
	a.HostClient.Dial = func(_ string) (net.Conn, error) { return ln.Dial() }
	a.String()
	fiber.ReleaseClient(c)
}

// signRequest signs an http.Request and returns the Authorization header value.
// disableURIPathEscaping controls whether '=' in paths is kept literal (true, S3 SDK style)
// or percent-encoded as %3D (false, Fluent Bit style).
func signRequest(method, uri, host, access, secret, region, dateStr string, disableURIPathEscaping bool) (string, error) {
	tdate, err := time.Parse(iso8601Format, dateStr)
	if err != nil {
		return "", err
	}

	req, err := http.NewRequest(method, uri, nil)
	if err != nil {
		return "", err
	}
	req.Host = host
	req.Header.Set("X-Amz-Content-Sha256", zeroLenSig)
	req.Header.Set("X-Amz-Date", dateStr)

	signedHdrs := []string{"host", "x-amz-content-sha256", "x-amz-date"}

	signer := v4.NewSigner()
	signErr := signer.SignHTTP(req.Context(),
		aws.Credentials{
			AccessKeyID:     access,
			SecretAccessKey: secret,
		},
		req, zeroLenSig, service, region, tdate, signedHdrs,
		func(options *v4.SignerOptions) {
			options.DisableURIPathEscaping = disableURIPathEscaping
		})
	if signErr != nil {
		return "", signErr
	}

	return req.Header.Get("Authorization"), nil
}

func TestCheckValidSignature(t *testing.T) {
	access := "testuser"
	secret := "testpassword"
	region := "us-east-1"
	host := "example.com"
	dateStr := "20260303T120000Z"

	tests := []struct {
		name                   string
		path                   string
		disableURIPathEscaping bool
		wantErr                bool
	}{
		{
			name:                   "S3 SDK style: simple path",
			path:                   "/bucket/object.txt",
			disableURIPathEscaping: true,
			wantErr:                false,
		},
		{
			name:                   "S3 SDK style: hive path with = literal",
			path:                   "/bucket/namespace=testns/pod=testpod/file.parquet",
			disableURIPathEscaping: true,
			wantErr:                false,
		},
		{
			name:                   "Fluent Bit style: hive path with = encoded as %3D",
			path:                   "/bucket/namespace=testns/pod=testpod/file.parquet",
			disableURIPathEscaping: false,
			wantErr:                false,
		},
		{
			name:                   "Fluent Bit style: simple path (no =)",
			path:                   "/bucket/object.txt",
			disableURIPathEscaping: false,
			wantErr:                false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			authHeader, err := signRequest("PUT", tt.path, host, access, secret, region, dateStr, tt.disableURIPathEscaping)
			if err != nil {
				t.Fatalf("signRequest: %v", err)
			}

			authData, err := ParseAuthorization(authHeader)
			if err != nil {
				t.Fatalf("ParseAuthorization: %v", err)
			}

			// Send the pre-signed request through Fiber and verify with CheckValidSignature
			app := fiber.New(fiber.Config{DisableStartupMessage: true})
			var verifyErr error

			app.Put(tt.path, func(c *fiber.Ctx) error {
				tdate, _ := time.Parse(iso8601Format, dateStr)
				verifyErr = CheckValidSignature(c, authData, secret, zeroLenSig, tdate, 0, false)
				return c.SendStatus(200)
			})

			ln := fasthttputil.NewInmemoryListener()
			go func() {
				if err := app.Listener(ln); err != nil {
					panic(err)
				}
			}()
			defer ln.Close()

			fc := fiber.AcquireClient()
			req := fc.Put("http://" + host + tt.path)
			req.HostClient.Dial = func(_ string) (net.Conn, error) { return ln.Dial() }
			req.Set("X-Amz-Content-Sha256", zeroLenSig)
			req.Set("X-Amz-Date", dateStr)
			req.Set("Authorization", authHeader)
			req.String()
			fiber.ReleaseClient(fc)

			if tt.wantErr && verifyErr == nil {
				t.Error("expected signature verification to fail, but it succeeded")
			}
			if !tt.wantErr && verifyErr != nil {
				t.Errorf("expected signature verification to succeed, but got: %v", verifyErr)
			}
		})
	}
}

func TestCheckValidSignature_WrongSecret(t *testing.T) {
	access := "testuser"
	secret := "testpassword"
	region := "us-east-1"
	host := "example.com"
	dateStr := "20260303T120000Z"
	path := "/bucket/namespace=testns/file.parquet"

	authHeader, err := signRequest("PUT", path, host, access, secret, region, dateStr, true)
	if err != nil {
		t.Fatalf("signRequest: %v", err)
	}

	authData, err := ParseAuthorization(authHeader)
	if err != nil {
		t.Fatalf("ParseAuthorization: %v", err)
	}

	app := fiber.New(fiber.Config{DisableStartupMessage: true})
	var verifyErr error

	app.Put(path, func(c *fiber.Ctx) error {
		tdate, _ := time.Parse(iso8601Format, dateStr)
		// Use wrong secret for verification
		verifyErr = CheckValidSignature(c, authData, "wrongpassword", zeroLenSig, tdate, 0, false)
		return c.SendStatus(200)
	})

	ln := fasthttputil.NewInmemoryListener()
	go func() {
		if err := app.Listener(ln); err != nil {
			panic(err)
		}
	}()
	defer ln.Close()

	fc := fiber.AcquireClient()
	req := fc.Put("http://" + host + path)
	req.HostClient.Dial = func(_ string) (net.Conn, error) { return ln.Dial() }
	req.Set("X-Amz-Content-Sha256", zeroLenSig)
	req.Set("X-Amz-Date", dateStr)
	req.Set("Authorization", authHeader)
	req.String()
	fiber.ReleaseClient(fc)

	if verifyErr == nil {
		t.Error("expected signature verification to fail with wrong secret, but it succeeded")
	}
}

func TestCheckValidSignature_DifferentEscapingProducesDifferentSignatures(t *testing.T) {
	access := "testuser"
	secret := "testpassword"
	region := "us-east-1"
	host := "example.com"
	dateStr := "20260303T120000Z"
	path := "/bucket/namespace=testns/pod=testpod/file.parquet"

	// Sign with DisableURIPathEscaping=true (S3 SDK: = stays literal)
	authS3, err := signRequest("PUT", path, host, access, secret, region, dateStr, true)
	if err != nil {
		t.Fatalf("signRequest S3: %v", err)
	}

	// Sign with DisableURIPathEscaping=false (Fluent Bit: = encoded as %3D)
	authFB, err := signRequest("PUT", path, host, access, secret, region, dateStr, false)
	if err != nil {
		t.Fatalf("signRequest FluentBit: %v", err)
	}

	s3Auth, _ := ParseAuthorization(authS3)
	fbAuth, _ := ParseAuthorization(authFB)

	if s3Auth.Signature == fbAuth.Signature {
		t.Error("expected different signatures for different URI escaping modes on a path with '=', but they are the same")
	}

	// For a path without '=', both escaping modes should produce the same signature
	simplePath := "/bucket/simple/object.txt"
	authSimpleS3, _ := signRequest("PUT", simplePath, host, access, secret, region, dateStr, true)
	authSimpleFB, _ := signRequest("PUT", simplePath, host, access, secret, region, dateStr, false)
	simpleS3, _ := ParseAuthorization(authSimpleS3)
	simpleFB, _ := ParseAuthorization(authSimpleFB)

	if simpleS3.Signature != simpleFB.Signature {
		t.Errorf("expected same signatures for path without '=', got S3=%s FluentBit=%s",
			simpleS3.Signature, simpleFB.Signature)
	}
}

func TestCheckValidSignature_BothEscapingModesAccepted(t *testing.T) {
	access := "testuser"
	secret := "testpassword"
	region := "us-east-1"
	host := "example.com"
	dateStr := "20260303T120000Z"
	path := "/bucket/year=2024/month=01/data.parquet"

	for _, mode := range []struct {
		name                   string
		disableURIPathEscaping bool
	}{
		{"S3 SDK style (= literal)", true},
		{"Fluent Bit style (= as %3D)", false},
	} {
		t.Run(mode.name, func(t *testing.T) {
			authHeader, err := signRequest("PUT", path, host, access, secret, region, dateStr, mode.disableURIPathEscaping)
			if err != nil {
				t.Fatalf("signRequest: %v", err)
			}

			// Verify the signatures are actually different for this path
			authData, err := ParseAuthorization(authHeader)
			if err != nil {
				t.Fatalf("ParseAuthorization: %v", err)
			}

			app := fiber.New(fiber.Config{DisableStartupMessage: true})
			var verifyErr error

			app.Put(path, func(c *fiber.Ctx) error {
				tdate, _ := time.Parse(iso8601Format, dateStr)
				verifyErr = CheckValidSignature(c, authData, secret, zeroLenSig, tdate, 0, false)
				return c.SendStatus(200)
			})

			ln := fasthttputil.NewInmemoryListener()
			go func() {
				if err := app.Listener(ln); err != nil {
					panic(err)
				}
			}()
			defer ln.Close()

			fc := fiber.AcquireClient()
			req := fc.Put("http://" + host + path)
			req.HostClient.Dial = func(_ string) (net.Conn, error) { return ln.Dial() }
			req.Set("X-Amz-Content-Sha256", zeroLenSig)
			req.Set("X-Amz-Date", dateStr)
			req.Set("Authorization", authHeader)
			req.String()
			fiber.ReleaseClient(fc)

			if verifyErr != nil {
				t.Errorf("CheckValidSignature should accept %s, but got: %v", mode.name, verifyErr)
			}
		})
	}
}

func TestCheckValidSignature_MultipleEqualsInPath(t *testing.T) {
	access := "testuser"
	secret := "testpassword"
	region := "us-east-1"
	host := "example.com"
	dateStr := "20260303T120000Z"

	paths := []string{
		"/bucket/partition_key=value/sort_key=123/file.txt",
		"/bucket/env=prod/service=api/version=v2/config.json",
		"/bucket/a=1/b=2/c=3/d=4/deep.parquet",
	}

	for _, path := range paths {
		for _, disableEscaping := range []bool{true, false} {
			modeName := "escaping-disabled"
			if !disableEscaping {
				modeName = "escaping-enabled"
			}
			name := fmt.Sprintf("%s/%s", modeName, path)

			t.Run(name, func(t *testing.T) {
				authHeader, err := signRequest("PUT", path, host, access, secret, region, dateStr, disableEscaping)
				if err != nil {
					t.Fatalf("signRequest: %v", err)
				}

				authData, err := ParseAuthorization(authHeader)
				if err != nil {
					t.Fatalf("ParseAuthorization: %v", err)
				}

				app := fiber.New(fiber.Config{DisableStartupMessage: true})
				var verifyErr error

				// Use a wildcard route to handle paths with multiple segments
				app.Put("/*", func(c *fiber.Ctx) error {
					tdate, _ := time.Parse(iso8601Format, dateStr)
					verifyErr = CheckValidSignature(c, authData, secret, zeroLenSig, tdate, 0, false)
					return c.SendStatus(200)
				})

				ln := fasthttputil.NewInmemoryListener()
				go func() {
					if err := app.Listener(ln); err != nil {
						panic(err)
					}
				}()
				defer ln.Close()

				fc := fiber.AcquireClient()
				req := fc.Put("http://" + host + path)
				req.HostClient.Dial = func(_ string) (net.Conn, error) { return ln.Dial() }
				req.Set("X-Amz-Content-Sha256", zeroLenSig)
				req.Set("X-Amz-Date", dateStr)
				req.Set("Authorization", authHeader)
				req.String()
				fiber.ReleaseClient(fc)

				if verifyErr != nil {
					t.Errorf("CheckValidSignature failed for path %q with %s: %v", path, modeName, verifyErr)
				}
			})
		}
	}
}

func TestCheckValidSignature_SignedHeadersMismatch(t *testing.T) {
	access := "testuser"
	secret := "testpassword"
	region := "us-east-1"
	host := "example.com"
	dateStr := "20260303T120000Z"
	path := "/bucket/object.txt"

	// Sign the request normally
	authHeader, err := signRequest("PUT", path, host, access, secret, region, dateStr, true)
	if err != nil {
		t.Fatalf("signRequest: %v", err)
	}

	authData, err := ParseAuthorization(authHeader)
	if err != nil {
		t.Fatalf("ParseAuthorization: %v", err)
	}

	// Tamper with the signed headers to simulate a mismatch
	authData.SignedHeaders = strings.Replace(authData.SignedHeaders, "host", "host;x-custom-header", 1)

	app := fiber.New(fiber.Config{DisableStartupMessage: true})
	var verifyErr error

	app.Put(path, func(c *fiber.Ctx) error {
		tdate, _ := time.Parse(iso8601Format, dateStr)
		verifyErr = CheckValidSignature(c, authData, secret, zeroLenSig, tdate, 0, false)
		return c.SendStatus(200)
	})

	ln := fasthttputil.NewInmemoryListener()
	go func() {
		if err := app.Listener(ln); err != nil {
			panic(err)
		}
	}()
	defer ln.Close()

	fc := fiber.AcquireClient()
	req := fc.Put("http://" + host + path)
	req.HostClient.Dial = func(_ string) (net.Conn, error) { return ln.Dial() }
	req.Set("X-Amz-Content-Sha256", zeroLenSig)
	req.Set("X-Amz-Date", dateStr)
	req.Set("Authorization", authHeader)
	req.String()
	fiber.ReleaseClient(fc)

	if verifyErr == nil {
		t.Error("expected signature verification to fail with tampered signed headers")
	}
}
