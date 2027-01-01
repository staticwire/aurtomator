# The image of every workflow job that runs in a container. The file is outside .github/, since
# Dependabot opens no docker pull request there, and Arch pushes each dated tag once.
FROM archlinux:base-devel-20261220.0.641360@sha256:754e5935939a70ad97ee24578ecab61bd0d04575d9d6ad0a4063bda57c825d36
