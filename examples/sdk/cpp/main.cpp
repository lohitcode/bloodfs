// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 BloodFS contributors
//
// S3 smoke-flow demo for BloodFS using the official AWS SDK for C++.

#include <aws/core/Aws.h>
#include <aws/core/auth/AWSCredentials.h>
#include <aws/core/client/ClientConfiguration.h>
#include <aws/core/http/HttpClient.h>
#include <aws/core/http/HttpRequest.h>
#include <aws/core/http/HttpResponse.h>
#include <aws/core/http/HttpTypes.h>
#include <aws/core/utils/memory/stl/AWSStringStream.h>
#include <aws/core/utils/stream/ResponseStream.h>
#include <aws/s3/S3Client.h>
#include <aws/s3/S3ClientConfiguration.h>
#include <aws/s3/S3Errors.h>
#include <aws/s3/model/CreateBucketRequest.h>
#include <aws/s3/model/DeleteObjectRequest.h>
#include <aws/s3/model/GetObjectRequest.h>
#include <aws/s3/model/HeadObjectRequest.h>
#include <aws/s3/model/ListObjectsV2Request.h>
#include <aws/s3/model/PutObjectRequest.h>

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr const char* kLang = "cpp";

std::string envOr(const char* name, const char* fallback) {
    const char* value = std::getenv(name);
    return (value != nullptr && value[0] != '\0') ? std::string(value) : std::string(fallback);
}

void log(const std::string& message) {
    std::cout << "[" << kLang << "] " << message << std::endl;
}

std::string errorText(const Aws::Client::AWSError<Aws::S3::S3Errors>& error) {
    std::ostringstream out;
    out << error.GetExceptionName()
        << " (HTTP " << static_cast<int>(error.GetResponseCode()) << "): " << error.GetMessage();
    return out.str();
}

std::string readStream(std::iostream& stream) {
    std::ostringstream out;
    out << stream.rdbuf();
    return out.str();
}

std::string trimTrailingSlashes(std::string value) {
    while (!value.empty() && value.back() == '/') {
        value.pop_back();
    }
    return value;
}

std::string stripScheme(const std::string& url, Aws::Http::Scheme& scheme) {
    const std::string http = "http://";
    const std::string https = "https://";
    scheme = Aws::Http::Scheme::HTTP;
    if (url.rfind(https, 0) == 0) {
        scheme = Aws::Http::Scheme::HTTPS;
        return url.substr(https.size());
    }
    if (url.rfind(http, 0) == 0) {
        return url.substr(http.size());
    }
    return url;
}

void waitReady(Aws::S3::S3Client& client) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(45);
    std::string lastError = "no attempt completed";
    while (std::chrono::steady_clock::now() < deadline) {
        auto outcome = client.ListBuckets();
        if (outcome.IsSuccess()) {
            return;
        }
        lastError = errorText(outcome.GetError());
        std::this_thread::sleep_for(std::chrono::seconds(1));
    }
    throw std::runtime_error("BloodFS not ready after 45s: " + lastError);
}

void ensureBucket(Aws::S3::S3Client& client, const std::string& bucket) {
    Aws::S3::Model::CreateBucketRequest request;
    request.SetBucket(bucket);
    auto outcome = client.CreateBucket(request);
    if (outcome.IsSuccess()) {
        log("created bucket " + bucket);
        return;
    }
    const auto& error = outcome.GetError();
    const std::string name = error.GetExceptionName();
    if (name == "BucketAlreadyOwnedByYou") {
        log("bucket " + bucket + " already exists");
        return;
    }
    throw std::runtime_error("CreateBucket " + bucket + ": " + errorText(error));
}

std::vector<std::string> listKeys(Aws::S3::S3Client& client, const std::string& bucket) {
    Aws::S3::Model::ListObjectsV2Request request;
    request.SetBucket(bucket);
    auto outcome = client.ListObjectsV2(request);
    if (!outcome.IsSuccess()) {
        throw std::runtime_error("ListObjectsV2 " + bucket + ": " + errorText(outcome.GetError()));
    }
    std::vector<std::string> keys;
    for (const auto& object : outcome.GetResult().GetContents()) {
        keys.push_back(object.GetKey());
    }
    return keys;
}

bool contains(const std::vector<std::string>& values, const std::string& needle) {
    return std::find(values.begin(), values.end(), needle) != values.end();
}

void run() {
    const std::string endpoint = trimTrailingSlashes(envOr("BLOODFS_ENDPOINT", "http://127.0.0.1:9000"));
    const std::string accessKey = envOr("AWS_ACCESS_KEY_ID", "bloodfs");
    const std::string secretKey = envOr("AWS_SECRET_ACCESS_KEY", "bloodfs-dev-secret");
    const std::string region = envOr("AWS_REGION", "us-east-1");
    const std::string bucket = envOr("BLOODFS_BUCKET", "sdk-cpp");

    Aws::S3::S3ClientConfiguration config;
    config.scheme = Aws::Http::Scheme::HTTP;
    config.endpointOverride = stripScheme(endpoint, config.scheme);
    config.region = region;
    config.connectTimeoutMs = 3000;
    config.requestTimeoutMs = 15000;
    // Path-style addressing is required for a custom endpoint such as http://bloodfs:9000.
    config.useVirtualAddressing = false;
    config.payloadSigningPolicy = Aws::Client::AWSAuthV4Signer::PayloadSigningPolicy::Never;

    Aws::Auth::AWSCredentials credentials(accessKey, secretKey);
    Aws::S3::S3Client client(credentials, nullptr, config);

    waitReady(client);
    log("BloodFS ready at " + endpoint);

    ensureBucket(client, bucket);

    const std::string key = "hello.txt";
    const std::string payload = "hello from C++ (AWS SDK for C++)\n";

    {
        Aws::S3::Model::PutObjectRequest request;
        request.SetBucket(bucket);
        request.SetKey(key);
        request.SetContentType("text/plain; charset=utf-8");
        auto body = Aws::MakeShared<Aws::StringStream>("PutObjectBody");
        *body << payload;
        request.SetBody(body);
        request.SetContentLength(static_cast<long long>(payload.size()));
        auto outcome = client.PutObject(request);
        if (!outcome.IsSuccess()) {
            throw std::runtime_error("PutObject " + key + ": " + errorText(outcome.GetError()));
        }
        log("PUT " + key + " (" + std::to_string(payload.size()) + " bytes)");
    }

    {
        Aws::S3::Model::GetObjectRequest request;
        request.SetBucket(bucket);
        request.SetKey(key);
        auto outcome = client.GetObject(request);
        if (!outcome.IsSuccess()) {
            throw std::runtime_error("GetObject " + key + ": " + errorText(outcome.GetError()));
        }
        const std::string got = readStream(outcome.GetResult().GetBody());
        if (got != payload) {
            throw std::runtime_error("GET body mismatch: got " + std::to_string(got.size()) + " bytes");
        }
        log("GET " + key + " verified (" + std::to_string(got.size()) + " bytes)");
    }

    if (!contains(listKeys(client, bucket), key)) {
        throw std::runtime_error("ListObjectsV2 missing " + key);
    }
    log("LIST sees " + key);

    {
        Aws::S3::Model::HeadObjectRequest request;
        request.SetBucket(bucket);
        request.SetKey(key);
        auto outcome = client.HeadObject(request);
        if (!outcome.IsSuccess()) {
            throw std::runtime_error("HeadObject " + key + ": " + errorText(outcome.GetError()));
        }
        const auto& result = outcome.GetResult();
        if (result.GetContentLength() != static_cast<long long>(payload.size())) {
            throw std::runtime_error(
                "HEAD Content-Length = " + std::to_string(result.GetContentLength()) +
                ", want " + std::to_string(payload.size()));
        }
        if (result.GetETag().empty()) {
            throw std::runtime_error("HEAD returned an empty ETag");
        }
        log("HEAD " + key + " Content-Length=" + std::to_string(result.GetContentLength()) +
            " ETag=" + result.GetETag());
    }

    {
        const Aws::String url =
            client.GeneratePresignedUrl(bucket, key, Aws::Http::HttpMethod::HTTP_GET, 60);

        auto httpClient = Aws::Http::CreateHttpClient(config);
        auto httpRequest = Aws::Http::CreateHttpRequest(
            url,
            Aws::Http::HttpMethod::HTTP_GET,
            Aws::Utils::Stream::DefaultResponseStreamFactoryMethod);
        auto response = httpClient->MakeRequest(httpRequest);
        if (!response) {
            throw std::runtime_error("presigned GET failed: no HTTP response");
        }
        if (response->GetResponseCode() != Aws::Http::HttpResponseCode::OK) {
            throw std::runtime_error(
                "presigned GET status = " +
                std::to_string(static_cast<int>(response->GetResponseCode())) + ", want 200");
        }
        const std::string got = readStream(response->GetResponseBody());
        if (got != payload) {
            throw std::runtime_error("presigned GET body mismatch");
        }
        log("presigned GET verified");
    }

    const std::string tempKey = "delete-me.txt";
    {
        Aws::S3::Model::PutObjectRequest request;
        request.SetBucket(bucket);
        request.SetKey(tempKey);
        auto body = Aws::MakeShared<Aws::StringStream>("PutTempBody");
        *body << "temporary\n";
        request.SetBody(body);
        request.SetContentLength(10);
        auto outcome = client.PutObject(request);
        if (!outcome.IsSuccess()) {
            throw std::runtime_error("PutObject " + tempKey + ": " + errorText(outcome.GetError()));
        }
    }
    {
        Aws::S3::Model::DeleteObjectRequest request;
        request.SetBucket(bucket);
        request.SetKey(tempKey);
        auto outcome = client.DeleteObject(request);
        if (!outcome.IsSuccess()) {
            throw std::runtime_error("DeleteObject " + tempKey + ": " + errorText(outcome.GetError()));
        }
    }
    if (contains(listKeys(client, bucket), tempKey)) {
        throw std::runtime_error("ListObjectsV2 still contains " + tempKey + " after DELETE");
    }
    log("DELETE " + tempKey + " verified");

    std::cout << "SDK DEMO OK: " << kLang << std::endl;
}

}  // namespace

int main() {
    Aws::SDKOptions options;
    Aws::InitAPI(options);
    int exitCode = 0;
    try {
        run();
    } catch (const std::exception& error) {
        std::cerr << "SDK DEMO FAILED: " << kLang << ": " << error.what() << std::endl;
        exitCode = 1;
    }
    Aws::ShutdownAPI(options);
    return exitCode;
}
