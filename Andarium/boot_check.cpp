// SPDX-License-Identifier: GPL-2.0-or-later
#include "android_boot.hpp"
#include "android_data_disk.hpp"

#include <cstdio>
#include <exception>

using namespace uml::android;

int main(int, char **argv)
try {
	const std::filesystem::path release{argv[1]};
	const std::filesystem::path data{argv[2]};
	(void)prepareDataDisk(readLayout(release / releaseLayout), data, 8);
	const Storage storage(release, data);
	const auto identity = storage.releaseIdentity();
	if (!identity)
		return 3;
	std::printf("release %s\n", identity->id.c_str());
	for (const auto root : {RootMode::off, RootMode::on}) {
		std::size_t length = 0;
		for (const auto &argument : storage.kernelArguments(
			     storage.selectBoot(BootMode::normal, root)))
			length += argument.size() + 1;
		const auto words = readKernelCommandLine(
			release / releaseCommandLine, storageArgumentPrefixes());
		for (const auto &word : words)
			length += word.size() + 1;
		std::printf("root %d: %zu command line bytes\n",
			    root == RootMode::on, length);
	}
} catch (const std::exception &error) {
	std::printf("refused: %s\n", error.what());
	return 2;
}
