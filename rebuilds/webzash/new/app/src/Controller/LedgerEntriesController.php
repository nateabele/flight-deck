<?php
declare(strict_types=1);

namespace App\Controller;

use Cake\Http\Response;

/** The entries of one ledger, the newest first. */
final class LedgerEntriesController extends LedgerReportController
{
    protected const array NEEDS = ['ledgerentries' => 'access reports'];
    protected const string PAGE = '/reports/ledgerentries';
    protected const string NAME = 'Ledger entries';

    public function ledgerentries(): ?Response
    {
        $this->title('Ledger Entries');
        $answer = $this->chosen();
        if ($answer !== null || $this->ledger === []) {
            return $answer;
        }
        $list = $this->listing($this->lines(), ['Entry.date' => 'desc'], $this->perPage());

        $form = $this->reportForm();
        if ($form === 'csv' || $form === 'xls') {
            $sheet = $this->startSheet();
            foreach ($list->rows as $entry) {
                $sheet->row(...$this->cells($entry));
            }

            return $this->download($sheet, 'ledgerentries', $form);
        }
        $this->set('printing', $form === 'print');
        if ($form === 'print') {
            $this->viewBuilder()->setLayout('print');
        }

        return null;
    }
}
