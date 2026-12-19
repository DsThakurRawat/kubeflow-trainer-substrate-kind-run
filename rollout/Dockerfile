FROM python:3.12-slim@sha256:83a3d520b9b3bb2e3e81f8fec33f263e4f51c64f08673e16aba0830a2d4a5a4b

RUN pip install --no-cache-dir boto3==1.35.99

WORKDIR /app
COPY harness.py policy_server.py trainer_step.py /app/

# default entrypoint is the rollout harness that runs inside the Substrate actor;
# the policy server and the trainer step override `command` in their manifests.
CMD ["python", "/app/harness.py"]
