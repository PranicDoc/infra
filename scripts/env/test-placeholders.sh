# Sourced by the stack tests: throwaway values for every variable the compose file requires.
export CPH_IMAGE=unused UI_IMAGE=unused PDFWORKER_IMAGE=unused CREDITSERVICE_IMAGE=unused
export POSTGRES_PASSWORD INTERNAL_API_KEY=unused CREDIT_API_KEY=unused
POSTGRES_PASSWORD="$(openssl rand -hex 16)"
export JWT_SECRET=unused TEMPLATE_JWT_SECRET=unused ENCRYPTION_KEY=unused
export REDIS_PASSWORD
REDIS_PASSWORD="$(openssl rand -hex 16)"
export ADMIN_PASSWORD=unused HEALER_A_PASSWORD=unused HEALER_B_PASSWORD=unused
export BASE_URL=http://localhost E2E_TEST_HEALER_ID=00000000-0000-7000-8000-0000000000b1
export STORAGE_ENDPOINT=http://s3.test:8333 STORAGE_HOST=s3.test STORAGE_BUCKET=pranicdoc-uat
export STORAGE_ACCESS_KEY=uat-test STORAGE_SECRET_KEY
STORAGE_SECRET_KEY="$(openssl rand -hex 24)"
