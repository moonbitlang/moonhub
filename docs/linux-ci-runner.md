# Linux VM runner

Linux VM providers run the MoonHub Runner directly inside an Ubuntu guest. The guest local Docker Engine runs workflow containers, services and Docker actions. A disposable ASG worker consumes one assignment and is retired after completion.

Enroll a disposable provider with `moonhub-runner run --mode asg --linux-vm`. The provider must use an Ubuntu 24.04 AMD64 VM AMI built from the native release bundle. The AMI includes the Runner, step launcher, Node runtimes, npm, `xxd`, Actions runtime and the local Docker Engine. Use `deploy/ubuntu/install-vm-runtime.sh` to install a verified bundle on a clean base before creating the encrypted AMI.

The VM account has passwordless sudo and access to the guest Docker socket. The disposable EC2 instance, its VPC policy, metadata disablement and external controller claim gate form the isolation boundary. Record the previous launch-template version before rollout, validate a canary workflow, and drain the pool before rollback.

## Build and test the native bundle

Run the following on a disposable Ubuntu 24.04 AMD64 VM with Docker, Buildx
and `sudo`. The bundle is compiled against Ubuntu 24.04.

```sh
bash deploy/package-linux-runner-release.sh /tmp/moonhub-linux-bundles
bash scripts/linux-vm-ci.sh /tmp/moonhub-linux-bundles/ubuntu-24.04.tar
```
