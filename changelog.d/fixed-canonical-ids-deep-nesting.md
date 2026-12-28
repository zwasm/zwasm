- **`ref.test` and `ref.cast` treat two equal types as equal however deeply
  their references nest.** Before, types whose references nested more than 64
  rec groups deep were taken as different at run time.
