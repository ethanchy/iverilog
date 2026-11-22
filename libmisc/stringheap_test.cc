/*
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2, or (at your option)
 * any later version.
 */

# include "StringHeap.h"

# include <iostream>
# include <sstream>
# include <vector>

struct SavedString {
      std::string text;
      const char* address;
      perm_string wrapped;
};

static bool check_strings(const char* name, const unsigned* lengths,
                          unsigned length_count, unsigned count)
{
      StringHeap heap;
      std::vector<SavedString> saved;
      saved.reserve(count);

      for (unsigned idx = 0; idx < count; ++idx) {
            std::ostringstream label;
            label << idx << ':';
            std::string input = label.str();
            input.resize(lengths[idx % length_count], 'a' + idx % 26);

            SavedString entry;
            entry.text = input;
            if (idx % 2 == 0) {
                  entry.wrapped = heap.make(input.c_str());
                  entry.address = entry.wrapped.str();
            } else {
                  entry.address = heap.add(input.c_str());
            }
            saved.push_back(entry);
      }

      for (unsigned idx = 0; idx < count; ++idx) {
            const SavedString& entry = saved[idx];
            const char* current = idx % 2 == 0 ? entry.wrapped.str() : entry.address;
            if (current == 0 || current != entry.address || entry.text != current) {
                  std::cerr << name << ": string " << idx
                            << " changed after later allocations\n";
                  return false;
            }
      }

      std::cout << name << ": " << count << " strings still valid\n";
      return true;
}

int main()
{
      const unsigned small[] = {13, 64, 255, 511};
      const unsigned mixed[] = {0, 7, 8191, 65534, 31, 65535, 131072, 1023};
      const unsigned exact_fill[] = {511, 65023};

      bool ok = check_strings("small strings", small, 4, 4096);
      ok = check_strings("mixed lengths", mixed, 8, 64) && ok;
      ok = check_strings("exact cell fill", exact_fill, 2, 16) && ok;
      return ok ? 0 : 1;
}
