#!/bin/sh
set -e

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
cd "$(dirname "$0")"
test -d vagrant-tart || git clone https://github.com/nicerloop/vagrant-tart.git
(
	cd vagrant-tart
	git pull
	docker run --rm -it -v "$(pwd)":/home/workspace mcr.microsoft.com/devcontainers/ruby:2-3.2-trixie bash -c "cd /home/workspace && bundle install && bundle exec rake build"
)
vagrant plugin install vagrant-tart/pkg/vagrant-tart-1.0.0.gem
