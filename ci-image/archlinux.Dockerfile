# The image of every workflow job that runs in a container. The file is outside .github/, since
# Dependabot opens no docker pull request there, and Arch pushes each dated tag once.
FROM archlinux:base-devel-20261122.0.629543@sha256:949ecb1661609ab7e8f6854ba03efd62792e7a796313738e94b040c095c20d91
